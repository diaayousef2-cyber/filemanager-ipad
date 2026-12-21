import Foundation
import FileManagerCore

/// Process-wide limits for in-flight browser response assembly (not retained consumer results).
/// Reserve the maximum, not Content-Length: an unknown or inaccurate header cannot expand the
/// aggregate. Nothing is written to disk; paused work has no URLSession task or response buffer.
final class HTTPBodyAdmission: @unchecked Sendable {
    static let shared = HTTPBodyAdmission(bytes: (DeviceBudget.highMemory ? 128 : 64) * 1_048_576, jobs: 32)
    final class Scope: @unchecked Sendable { fileprivate var closed = false } // Protected by its admission lock.
    private typealias Continuation = CheckedContinuation<Void, Error>
    private struct Waiter {
        let id: UUID
        let scope: Scope
        let cost: Int
        let resume: Continuation
        var bypasses = 0
    }

    private let lock = NSLock(), capacity: Int, jobs: Int, queueLimit: Int
    private var used = 0, active: [UUID: Int] = [:], pending: [Waiter] = []
    init(bytes: Int, jobs: Int, queueLimit: Int = 256) {
        capacity = max(1, bytes); self.jobs = max(1, jobs); self.queueLimit = max(0, queueLimit)
    }

    var occupancy: (requests: Int, bytes: Int, waiting: Int) { lock.withLock { (active.count, used, pending.count) } }
    func isOpen(_ scope: Scope) -> Bool { lock.withLock { !scope.closed } }

    func acquire(_ id: UUID, cost: Int, scope: Scope) async throws {
        guard (0...capacity).contains(cost) else { throw FMError.tooLarge }
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (resume: Continuation) in
                lock.lock()
                if scope.closed || Task.isCancelled { lock.unlock(); resume.resume(throwing: CancellationError()); return }
                if pending.isEmpty, fits(cost) {
                    active[id] = cost; used += cost
                    lock.unlock(); resume.resume(); return
                }
                guard pending.count < queueLimit else {
                    lock.unlock()
                    resume.resume(throwing: FMError.unsupported("Too many browser requests are waiting. Try again after the current requests finish."))
                    return
                }
                pending.append(Waiter(id: id, scope: scope, cost: cost, resume: resume))
                let ready = admitWaiting()
                lock.unlock()
                for wake in ready { wake.resume() }
            }
        } onCancel: { self.cancelWaiting(id) }
    }

    func release(_ id: UUID) {
        let ready: [Continuation] = lock.withLock {
            guard let cost = active.removeValue(forKey: id) else { return [] }
            used -= cost
            return admitWaiting()
        }
        for wake in ready { wake.resume() }
    }

    /// Closing one client rejects its own waiters immediately, even when other clients fill the pool.
    /// Active requests release on actual URLSession completion so cancellation cannot overbook memory.
    func close(_ scope: Scope) {
        let (cancelled, ready): ([Continuation], [Continuation]) = lock.withLock {
            guard !scope.closed else { return ([], []) }
            scope.closed = true
            let removed = pending.compactMap { $0.scope === scope ? $0.resume : nil }
            pending.removeAll { $0.scope === scope }
            return (removed, admitWaiting())
        }
        for wake in cancelled { wake.resume(throwing: CancellationError()) }
        for wake in ready { wake.resume() }
    }

    private func cancelWaiting(_ id: UUID) {
        let (cancelled, ready): (Continuation?, [Continuation]) = lock.withLock {
            guard let i = pending.firstIndex(where: { $0.id == id }) else { return (nil, []) }
            let removed = pending.remove(at: i)
            return (removed.resume, admitWaiting())
        }
        cancelled?.resume(throwing: CancellationError())
        for wake in ready { wake.resume() }
    }

    // Called only with the lock held. A few small previews can use the remainder of a busy
    // pool without starving the first waiting large image. Bound the queue and its scan cost.
    private func fits(_ cost: Int) -> Bool { active.count < jobs && cost <= capacity - used }
    private func admitWaiting() -> [Continuation] {
        var ready: [Continuation] = []
        while active.count < jobs, let first = pending.first {
            let i: Int
            if fits(first.cost) { i = 0 }
            else {
                guard first.bypasses < 4, let smaller = pending.indices.dropFirst().first(where: { fits(pending[$0].cost) }) else { break }
                pending[0].bypasses += 1; i = smaller
            }
            let admitted = pending.remove(at: i)
            active[admitted.id] = admitted.cost; used += admitted.cost
            ready.append(admitted.resume)
        }
        return ready
    }
}
