import Foundation

/// Admission for decoded thumbnail pixels, including warm disk hits. This is a
/// bound on in-flight bitmap output, not a claim about opaque codec allocations.
public actor ThumbnailAdmission {
    public let capacity: Int
    public let concurrency: Int
    private struct Waiting {
        let id: UUID; let bytes: Int; var urgent: Bool
        let continuation: CheckedContinuation<Void, Error>
    }
    private var waiting: [Waiting] = []
    private var active: [UUID: Int] = [:]
    private var used = 0, visibleStreak = 0
    private var promoted: Set<UUID> = []

    public init(bytes: Int, jobs: Int) {
        capacity = max(1, bytes); concurrency = max(1, jobs)
    }
    public static func pixelBytes(side: Int, frames: Int) -> Int {
        let side = min(4096, max(1, side)), frames = min(256, max(1, frames))
        return side * side * 4 * frames
    }
    /// A generated square packet should not consume the general 64 MiB cache
    /// limit to decode a tiny still. Includes generous per-frame/container overhead.
    public static func encodedLimit(side: Int, frames: Int) -> Int {
        let count = min(256, max(1, frames))
        return min(64 * 1_048_576 + 64, pixelBytes(side: side, frames: count) + count * 4096 + 4096)
    }

    public nonisolated func run<Value: Sendable>(ticket: UUID, bytes: Int, urgent: Bool,
                                                 _ work: @Sendable () async throws -> Value) async throws -> Value {
        try await acquire(ticket, bytes: bytes, urgent: urgent)
        do {
            try Task.checkCancellation()
            let value = try await work()
            try Task.checkCancellation()
            await release(ticket)
            return value
        } catch { await release(ticket); throw error }
    }
    public func promote(_ ticket: UUID) {
        if let i = waiting.firstIndex(where: { $0.id == ticket }) { waiting[i].urgent = true; drain() }
        else if active[ticket] == nil {
            if promoted.count >= 512 { promoted.removeAll(keepingCapacity: true) }
            promoted.insert(ticket)
        }
    }
    private func acquire(_ id: UUID, bytes: Int, urgent: Bool) async throws {
        try Task.checkCancellation()
        let promotedNow = promoted.remove(id) != nil
        let cost = min(capacity, max(1, bytes))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { c.resume(throwing: CancellationError()); return }
                waiting.append(Waiting(id: id, bytes: cost, urgent: urgent || promotedNow, continuation: c))
                drain()
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func drain() {
        while active.count < concurrency, !waiting.isEmpty {
            let oldestBackground = waiting.firstIndex { !$0.urgent }
            let index: Int
            if visibleStreak >= 8, let oldestBackground { index = oldestBackground }
            else { index = waiting.firstIndex(where: { $0.urgent }) ?? 0 }
            // Do not let a stream of tiny requests indefinitely bypass a large
            // waiter. A cancelled admission is returned exactly once.
            guard waiting[index].bytes <= capacity - used else { return }
            let next = waiting.remove(at: index)
            used += next.bytes; active[next.id] = next.bytes
            visibleStreak = next.urgent && oldestBackground != nil ? min(8, visibleStreak + 1) : 0
            next.continuation.resume()
        }
    }
    private func release(_ id: UUID) {
        if let bytes = active.removeValue(forKey: id) { used -= bytes; drain() }
    }
    private func cancel(_ id: UUID) {
        promoted.remove(id)
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).continuation.resume(throwing: CancellationError()); drain()
        }
        // Active native work owns its bytes until it actually unwinds.
    }
}
