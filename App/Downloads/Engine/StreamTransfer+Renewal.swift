import Foundation
import FileManagerCore

// Keys of encrypted streams, and fresh addresses when the old ones run out.
extension StreamTransfer {
    /// A length or matching endpoints cannot establish that a replacement playlist is the same
    /// rendition. Compare each retained media and framed subtitle byte, bounded to one input
    /// piece and a 128 KiB read window; never append, truncate or checkpoint during the check.
    func matchesSaved(legacyTracksOnly: Bool = false) async throws -> Bool {
        try validateInput()
        let indexes = progress.tracks.indices.filter { index in
            let state = progress.tracks[index]
            return (state.appended > 0 || (state.wholePrefix ?? 0) > 0) && (!legacyTracksOnly || plan.tracks[index].pieces.contains(where: Self.isLegacySlice))
        }
        let amount = indexes.reduce(Int64(0)) { $0 + (progress.tracks[$1].retained ?? 0) }
        lock.withLock { checkedSaved = 0; toCheck = amount }
        for index in indexes {
            guard try await matchesTrack(index, progress.tracks[index]) else { return false }
        }
        return true
    }

    /// A persisted synthetic slice from the earlier planner: keep its spool and shape on
    /// resume, but verify the group against ONE complete response before publishing the file.
    static func isLegacySlice(_ piece: StreamPlanPiece) -> Bool {
        piece.range != nil && piece.resourceLength != nil && piece.rangeCondition == nil
    }
    private struct PrefixMatched: Error {}
    private func matchesTrack(_ index: Int, _ state: StreamProgress.Track) async throws -> Bool {
        let track = plan.tracks[index], reader = Owned(try spools[index].reader())
        var consumed: Int64 = 0, number = 0
        let counted: @Sendable (Int) -> Void = { [self] n in lock.withLock { checkedSaved += Int64(n) } }
        // Stop the HTTP read exactly after a retained unfinished prefix. The ordinary resume
        // path compares that prefix again against the response that actually appends its suffix.
        func whole(_ piece: StreamPlanPiece, prefix: Int64? = nil) async throws -> Int64 {
            final class Count: @unchecked Sendable { var n: Int64 = 0 }
            let count = Count()
            do {
                return try await readWhole(piece, track: index) { bytes in
                    let size = prefix.map { Int(min(Int64(bytes.count), $0 - count.n)) } ?? bytes.count
                    guard try Self.matches(size == bytes.count ? bytes : Data(bytes.prefix(size)), in: reader.value, didRead: counted) else { throw FileChanged(relinked: true) }
                    count.n += Int64(size)
                    if count.n == prefix { throw PrefixMatched() }
                }
            } catch is PrefixMatched { return count.n }
        }
        do {
            while number < state.appended {
                try Task.checkCancellation()
                let source = track.pieces[number]
                if Self.isLegacySlice(source) {
                    guard let total = source.resourceLength, source.range?.offset == 0, !source.isInit, source.key == nil else { return false }
                    var extent: Int64 = 0
                    while number < state.appended && extent < total {
                        let next = track.pieces[number]
                        guard Self.isLegacySlice(next), next.url == source.url, next.resourceLength == total,
                              next.region == source.region, let span = try StreamBodyWindow.range(next.range), span.lowerBound == extent else { return false }
                        extent = span.upperBound; number += 1
                    }
                    var one = source; one.range = nil; one.wholeResource = true
                    guard extent == total || number == state.appended else { return false }
                    let remaining = state.length - consumed
                    guard remaining >= 0 else { return false }
                    consumed += try await whole(one, prefix: extent == total ? nil : remaining)
                } else if source.wholeResource == true {
                    consumed += try await whole(source); number += 1
                } else {
                    let n = number
                    let amount: Int64 = try await StreamOversizeLane.shared.withResult {
                        let data = try await self.piece(index, n, limit: self.limits.exceptional)
                        var count = Int64(data.count)
                        if track.role == .subtitle {
                            let frame = Self.subtitleFrame(bytes: data.count, region: source.region)
                            guard try Self.matches(frame, in: reader.value, didRead: counted) else { throw FileChanged(relinked: true) }
                            count += Int64(frame.count)
                        }
                        guard try Self.matches(data, in: reader.value, didRead: counted) else { throw FileChanged(relinked: true) }
                        return count
                    }
                    consumed += amount; number += 1
                }
                guard consumed <= state.length else { return false }
            }
            guard consumed == state.length else { return false }
            if let prefix = state.wholePrefix, prefix > 0 {
                guard number < track.pieces.count, track.pieces[number].wholeResource == true else { return false }
                return try await whole(track.pieces[number], prefix: prefix) == prefix
            }
        } catch is FileChanged { return false }
        return true
    }

    static func matches(_ bytes: Data, in reader: MediaByteSource, didRead: (Int) -> Void = { _ in }) throws -> Bool {
        var at = bytes.startIndex
        while at < bytes.endIndex {
            try Task.checkCancellation()
            let count = min(128 * 1024, bytes.endIndex - at), part = try reader.read(count)
            guard !part.isEmpty, part.count <= count, part.elementsEqual(bytes[at..<(at + part.count)]) else { return false }
            at += part.count; didRead(part.count)
        }
        return true
    }

    func key(_ index: Int, _ key: HLSKey) async throws -> Data {
        if let inline = key.inline { return inline }
        enum Lookup { case known(Data), pending(UUID, Task<Data, Error>) }
        let lookup: Lookup = try lock.withLock {
            guard !stopping else { throw CancellationError() }
            if let known = progress.keys[index] { return .known(known) }
            if let running = keyTasks[index] { return .pending(running.id, running.task) }
            let id = UUID()
            let made = Task { [http] () throws -> Data in
                guard let url = key.url else { throw FMError.invalidData }
                var clock = RetryClock(limit: 8)
                while true {
                    do {
                        let (data, _) = try await http.fetch(URLRequest(url: url), limit: 64, media: false)
                        // Some servers send the key as hex text.
                        if data.count == 16 { return data }
                        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        if text.count == 32, let bytes = Self.hex(text) { return bytes }
                        if let decoded = Data(base64Encoded: text), decoded.count == 16 { return decoded }
                        throw FMError.unsupported("The stream’s key could not be read. It may be protected by DRM.")
                    } catch {
                        let problem = TransferProblem.classify(error)
                        guard try await clock.wait(for: problem) else { throw error }
                    }
                }
            }
            keyTasks[index] = (id, made)
            return .pending(id, made)
        }
        switch lookup {
        case .known(let value): return value
        case .pending(let id, let task):
            do {
                let value = try await Self.join(task)
                lock.withLock {
                    guard keyTasks[index]?.id == id else { return }
                    progress.keys[index] = value; keyTasks[index] = nil; dirty = true
                }
                return value
            } catch {
                lock.withLock { if keyTasks[index]?.id == id { keyTasks[index] = nil } }
                throw error
            }
        }
    }

    /// Piece workers are cancelled together. Propagating their cancellation to
    /// a shared request also handles a sibling failing while this request is
    /// waiting offline, even when the enclosing transfer itself wasn't cancelled.
    static func join<T: Sendable>(_ task: Task<T, Error>) async throws -> T {
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    static func hex(_ text: String) -> Data? {
        var bytes: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte); index = next
        }
        return Data(bytes)
    }

    func coordinatorVersion(_ track: Int) -> Int { coordinator.version(track) }

    /// Reads the playlist again and takes fresh addresses for the same pieces.
    func renew(_ track: Int) async throws -> Bool {
        let current = lock.withLock { plan }
        guard let result = try await refresh(track, current) else { return false }
        let fresh = result.pieces
        try Self.validate(pieces: fresh, role: current.tracks[track].role, keys: result.keys)
        return lock.withLock {
            if result.keys != plan.keys, result.keys.count >= plan.keys.count { plan.keys = result.keys; plan.journalRevision = UUID(); dirty = true }
            var pieces = plan.tracks[track].pieces, changed = false
            /// Takes the address and the part of `renewed`; false when it is cut differently than the piece it stands for.
            func take(_ renewed: StreamPlanPiece, at index: Int) -> Bool {
                let old = pieces[index]
                guard old.isInit == renewed.isInit, old.wholeResource == renewed.wholeResource, old.resourceLength == renewed.resourceLength else { return false }
                guard renewed.url != old.url || renewed.range != old.range else { return true }
                pieces[index].url = renewed.url; pieces[index].range = renewed.range; pieces[index].rangeCondition = renewed.rangeCondition
                changed = true
                return true
            }
            if plan.format == .hls || plan.tracks[track].playlist != nil {
                // Match by media sequence number and kind; a live window may have moved on.
                struct Position: Hashable { let sequence: UInt64; let header: Bool }
                var lookup: [Position: StreamPlanPiece] = [:]
                for piece in fresh { lookup[Position(sequence: piece.sequence, header: piece.isInit)] = piece }
                for index in pieces.indices {
                    guard let renewed = lookup[Position(sequence: pieces[index].sequence, header: pieces[index].isInit)] else { continue }
                    guard take(renewed, at: index) else { return false }
                }
            } else {
                // The window of a broadcast has moved on: the same place in it is another piece.
                guard fresh.count == pieces.count, !plan.live else { return false }
                for index in pieces.indices { guard take(fresh[index], at: index) else { return false } }
            }
            guard changed else { return false }
            plan.tracks[track].pieces = pieces; plan.journalRevision = UUID(); dirty = true
            return true
        }
    }

    /// One renewal at a time per track; pieces that failed together share it.
    final class Coordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var versions: [Int: Int] = [:]
        private var running: [Int: (id: UUID, task: Task<Bool, Error>)] = [:]
        private var last: [Int: ContinuousClock.Instant] = [:]
        private var stopped = false
        func stop() {
            let tasks = lock.withLock { stopped = true; return running.values.map { $0.task } }
            for task in tasks { task.cancel() }
        }
        func version(_ track: Int) -> Int { lock.withLock { versions[track] ?? 0 } }
        func renew(track: Int, seen: Int, work: @escaping @Sendable () async throws -> Bool) async throws -> Bool {
            enum Lookup { case ready(Bool), pending(UUID, Task<Bool, Error>) }
            let lookup: Lookup = try lock.withLock {
                guard !stopped else { throw CancellationError() }
                if (versions[track] ?? 0) != seen { return .ready(true) }
                if let running = running[track] { return .pending(running.id, running.task) }
                if let previous = last[track], ContinuousClock.now - previous < .seconds(15) { return .ready(false) }
                let id = UUID(), task = Task { try await work() }
                running[track] = (id, task)
                return .pending(id, task)
            }
            switch lookup {
            case .ready(let result): return result
            case .pending(let id, let task):
                do {
                    let result = try await StreamTransfer.join(task)
                    lock.withLock {
                        guard running[track]?.id == id else { return }
                        running[track] = nil; last[track] = .now
                        if result { versions[track, default: 0] += 1 }
                    }
                    return result
                } catch {
                    lock.withLock { if running[track]?.id == id { running[track] = nil } }
                    throw error
                }
            }
        }
    }
}
