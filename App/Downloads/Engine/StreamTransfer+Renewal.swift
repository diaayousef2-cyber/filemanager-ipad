import Foundation
import FileManagerCore

// Keys of encrypted streams, and fresh addresses when the old ones run out.
extension StreamTransfer {
    /// Whether this plan, at new addresses, is the video the saved pieces came from: the first and the last piece
    /// of each track are fetched again and compared. A track that came as one piece is compared as far as it is here.
    func matchesSaved() async throws -> Bool {
        try validateInput()
        for (index, state) in progress.tracks.enumerated() where state.appended > 0 && plan.tracks[index].role != .subtitle {
            let whole = plan.tracks[index].pieces.prefix(state.appended).contains { $0.wholeResource == true }
            guard try await whole ? wholeMatches(index, state) : endsMatch(index, state) else { return false }
        }
        return true
    }
    private func endsMatch(_ index: Int, _ state: StreamProgress.Track) async throws -> Bool {
        let pieces = plan.tracks[index].pieces
        var opening = 0, prefix = Data()
        // An initialization section is alike for many videos: go on to the first real piece.
        while opening < state.appended {
            prefix.append(try await piece(index, opening, limit: limits.exceptional))
            opening += 1
            if !pieces[opening - 1].isInit { break }
        }
        let source = Owned(try spools[index].reader())
        guard try Self.matches(prefix, in: source.value) else { return false }
        guard state.appended > opening else { return true }
        let last = try await piece(index, state.appended - 1, limit: limits.exceptional)
        var skip = state.length - Int64(prefix.count) - Int64(last.count)
        guard skip >= 0 else { return false }
        while skip > 0 {
            try Task.checkCancellation()
            let step = try source.value.read(Int(min(skip, 8 * 1_048_576))).count
            guard step > 0 else { return false }
            skip -= Int64(step)
        }
        return try Self.matches(last, in: source.value)
    }
    private func wholeMatches(_ index: Int, _ state: StreamProgress.Track) async throws -> Bool {
        let reader = Owned(try spools[index].reader())
        var consumed: Int64 = 0
        do {
            for number in 0..<state.appended {
                try Task.checkCancellation()
                let source = plan.tracks[index].pieces[number]
                if source.wholeResource == true {
                    consumed += try await readWhole(source, track: index) { bytes in
                        guard try Self.matches(bytes, in: reader.value) else { throw FileChanged(relinked: true) }
                    }
                } else {
                    let data = try await piece(index, number, limit: limits.exceptional)
                    guard try Self.matches(data, in: reader.value) else { return false }
                    consumed += Int64(data.count)
                }
            }
        } catch is FileChanged { return false }
        return consumed == state.length
    }

    static func matches(_ bytes: Data, in reader: MediaByteSource) throws -> Bool {
        var at = bytes.startIndex
        while at < bytes.endIndex {
            try Task.checkCancellation()
            let count = min(128 * 1024, bytes.endIndex - at), part = try reader.read(count)
            guard !part.isEmpty, part.count <= count, part.elementsEqual(bytes[at..<(at + part.count)]) else { return false }
            at += part.count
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
