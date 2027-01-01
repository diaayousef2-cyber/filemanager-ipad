import Foundation

/// Bounds work before loading source bytes, so offscreen tasks cannot flood RAM. Urgent work (a
/// cell on screen) normally goes before the rest, FIFO within each lane. Background work
/// already waiting receives a turn after at most eight foreground admissions. A ticket waiting as other work
/// can be promoted when a cell on screen starts waiting for the same result.
actor ThumbnailGate {
    static let shared = ThumbnailGate()
    private var available: Int
    init(jobs: Int = DeviceBudget.thumbnailJobs) { available = max(1, jobs) }
    var waitingCount: Int { waiters.count }
    private struct Waiter { let ticket: UUID; var urgent: Bool; let continuation: CheckedContinuation<Void, Error> }
    private var waiters: [Waiter] = []
    private var foregroundStreak = 0
    /// Promoted before they started waiting.
    private var promoted: Set<UUID> = []
    func acquire(ticket: UUID = UUID(), urgent: Bool = false) async throws {
        try Task.checkCancellation()
        let wasPromoted = promoted.remove(ticket) != nil
        let urgent = urgent || wasPromoted
        if available > 0 { available -= 1; return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiters.append(Waiter(ticket: ticket, urgent: urgent, continuation: continuation)) }
            }
        } onCancel: { Task { await self.cancel(ticket) } }
    }
    func promote(_ ticket: UUID) {
        if let index = waiters.firstIndex(where: { $0.ticket == ticket }) { waiters[index].urgent = true }
        else { if promoted.count >= 512 { promoted.removeAll() }; promoted.insert(ticket) }
    }
    /// The work is over: a promotion it never needed here does not stay.
    func forget(_ ticket: UUID) { promoted.remove(ticket) }
    func release() {
        guard !waiters.isEmpty else { foregroundStreak = 0; available += 1; return }
        let background = waiters.firstIndex { !$0.urgent }
        let index = foregroundStreak >= 8 ? (background ?? 0) : waiters.firstIndex(where: \.urgent) ?? 0
        let next = waiters.remove(at: index)
        foregroundStreak = next.urgent && background != nil ? min(8, foregroundStreak + 1) : 0
        next.continuation.resume()
    }
    private func cancel(_ ticket: UUID) {
        promoted.remove(ticket)
        if let index = waiters.firstIndex(where: { $0.ticket == ticket }) { waiters.remove(at: index).continuation.resume(throwing: CancellationError()) }
    }
}
