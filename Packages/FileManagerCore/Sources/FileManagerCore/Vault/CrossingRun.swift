import Foundation

enum CrossingRecoveryError: LocalizedError {
    case incompleteOriginal, unverifiedOriginal, publicMergeChanged
    var errorDescription: String? {
        switch self {
        case .publicMergeChanged: return "The destination folder changed or could not be identified. Restore the original folder and resume, or cancel and choose the destination again."
        case .incompleteOriginal: return "The original disappeared and an incomplete copy remains. The transfer was kept for recovery; cancel explicitly to discard it."
        case .unverifiedOriginal: return "The remaining copy could not be verified. The transfer was kept for recovery."
        }
    }
}

enum CrossingItemError: Error, Equatable {
    case sourceMissing, sourceChanged
    var message: String {
        switch self {
        case .sourceMissing: return "The item is no longer there."
        case .sourceChanged: return "The file changed while it was being transferred. Try again."
        }
    }
}

/// The state of one running crossing, shared with its background steps.
final class CrossingRun: @unchecked Sendable {
    let plan: CrossingPlan
    let journal: CrossingJournal
    let folder: URL
    let publicRoot: URL
    let hasPublicMerges: Bool
    private let report: @Sendable (CrossingProgress) -> Void
    private let fault: CrossingFault?
    private let lock = NSLock()
    private var progress: CrossingProgress
    /// Bytes of each unfinished file counted so far.
    private var partial: [Int: Int64] = [:]
    private var lastReport: TimeInterval = 0

    init(plan: CrossingPlan, journal: CrossingJournal, folder: URL, publicRoot: URL, report: @escaping @Sendable (CrossingProgress) -> Void, fault: CrossingFault?) {
        self.plan = plan; self.journal = journal; self.folder = folder; self.publicRoot = publicRoot; self.report = report; self.fault = fault
        hasPublicMerges = plan.direction == .intoPublic && plan.nodes.contains { $0.mergePath != nil }
        progress = VaultStore.progress(plan, journal.state)
        partial = journal.state.bytes
    }
    func hit(_ point: String) throws { try fault?(point) }
    func current(_ name: String) { lock.withLock { progress.current = name }; publish(force: false) }
    /// Node `index` has `total` bytes written now.
    func advance(node index: Int, to total: Int64) {
        lock.withLock {
            let before = partial[index] ?? 0
            partial[index] = total
            progress.bytesDone = max(0, progress.bytesDone + total - before)
        }
        publish(force: false)
    }
    func changed(_ index: Int, from oldSize: Int64, to newSize: Int64) {
        lock.withLock {
            progress.bytesTotal += newSize - oldSize
            progress.bytesDone -= partial[index] ?? 0
            partial[index] = 0
        }
        publish(force: true)
    }
    func finished(_ index: Int) {
        lock.withLock {
            let size = journal.changed(index)?.size ?? plan.nodes[index].size
            progress.bytesDone += max(0, size - (partial[index] ?? 0))
            partial[index] = nil
            progress.itemsDone += 1
        }
    }
    func publish(force: Bool) {
        let value: CrossingProgress? = lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            guard force || now - lastReport >= 0.1 else { return nil }
            lastReport = now
            return progress
        }
        if let value { report(value) }
    }
}
