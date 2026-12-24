import Foundation
import FileManagerCore

/// One serial writer, not one task (and one JSON buffer) per progress sample.
/// Replace a waiting value for the same destination. Flush and deletion are ordered
/// barriers: a later save must never jump back over either one.
final class RecordWriter: @unchecked Sendable {
    enum Target: Hashable, Sendable {
        case record(UUID, privately: Bool, session: UUID? = nil), receipts, statistics
        var isPrivate: Bool { if case .record(_, true, _) = self { return true }; return false }
    }
    typealias Commit = @Sendable (Target, Data?) async throws -> Void

    private enum Value: Sendable {
        case record(DownloadRecord), receipts([DownloadReceipt]), statistics(DownloadStatistics)
        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            // Dictionaries in headers and stream plans must serialize the same way
            // each time for no-change detection, including in the vault's writer.
            encoder.outputFormatting = .sortedKeys
            switch self {
            case .record(let record): return try encoder.encode(record)
            case .receipts(let receipts): return try encoder.encode(receipts)
            case .statistics(let statistics): return try encoder.encode(statistics)
            }
        }
    }
    private enum Operation: Sendable {
        case save(Target, Value)
        case discard(Target, CheckedContinuation<Bool, Never>)
        case flush(endingPrivateSession: Bool, CheckedContinuation<Set<Target>, Never>)
    }
    private final class Node {
        var operation: Operation
        var next: Node?
        init(_ operation: Operation) { self.operation = operation }
    }

    private let root: URL
    let plans: DownloadPlanJournal?
    private let commit: Commit
    private let lock = NSLock()
    // All queue state is protected by the lock, including scheduling the single drainer.
    private var head: Node?, tail: Node?, latest: [Target: Node] = [:], active = false
    // Accessed exclusively by that drainer, never by callers. A failure isn't marked
    // saved; the latest unsaved value gets another chance at a flush boundary.
    private var failures: [Target: Value] = [:], publicDigests: [Target: Data] = [:]

    init(root: URL, plans: DownloadPlanJournal? = nil, commit: @escaping Commit) { self.root = root; self.plans = plans; self.commit = commit }

    convenience init(root: URL, vault: VaultStore) {
        self.init(root: root, plans: DownloadPlanJournal(root: root, vault: vault)) { target, data in
            let folder: URL, file: URL
            switch target {
            case .record(let id, true, let token):
                guard let token else { throw FMError.locked }
                if let data { try await vault.saveTransferState(id, data, session: token) }
                else { try await vault.discardTransfer(id, session: token) }
                return
            case .record(let id, false, _):
                folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
                file = folder.appendingPathComponent("record.json")
            case .receipts:
                folder = root; file = root.appendingPathComponent("Receipts.json")
            case .statistics:
                folder = root; file = root.appendingPathComponent("Statistics.json")
            }
            if let data {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try DurableMetadata.write(data, to: file)
            } else if case .record = target {
                do { try FileManager.default.removeItem(at: folder) }
                catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { }
            }
        }
    }

    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func save(_ record: DownloadRecord, privately: Bool) {
        var record = record
        // Names and passwords go into the Keychain, never into a file that is not sealed.
        if !privately { record.secrets = nil }
        enqueue(.save(.record(record.id, privately: privately, session: privately ? record.ownerSession : nil), .record(record)))
    }
    func saveStatistics(_ statistics: DownloadStatistics) { enqueue(.save(.statistics, .statistics(statistics))) }
    func saveReceipts(_ receipts: [DownloadReceipt]) { enqueue(.save(.receipts, .receipts(receipts))) }

    @discardableResult
    func flush(endingPrivateSession: Bool = false) async -> Set<Target> {
        await withCheckedContinuation { enqueue(.flush(endingPrivateSession: endingPrivateSession, $0)) }
    }
    @discardableResult
    func discard(_ id: UUID, privately: Bool, session: UUID? = nil) async -> Bool {
        await withCheckedContinuation { enqueue(.discard(.record(id, privately: privately, session: privately ? session : nil), $0)) }
    }

    private func enqueue(_ operation: Operation) {
        let start = lock.withLock {
            let node: Node
            switch operation {
            case .save(let key, _):
                if let pending = latest[key] { pending.operation = operation; return false }
                node = Node(operation); latest[key] = node
            case .discard(let key, _):
                // No point writing an obsolete checkpoint just to delete it. An
                // already executing write still finishes before this deletion.
                if let pending = latest.removeValue(forKey: key) { pending.operation = operation; return false }
                node = Node(operation)
            case .flush:
                latest.removeAll(keepingCapacity: true)
                node = Node(operation)
            }
            if let tail { tail.next = node } else { head = node }
            tail = node
            guard !active else { return false }
            active = true; return true
        }
        if start { Task.detached(priority: .utility) { await self.drain() } }
    }

    private func take() -> Operation? {
        lock.withLock {
            guard let node = head else { active = false; return nil }
            head = node.next; node.next = nil
            if head == nil { tail = nil }
            if case .save(let key, _) = node.operation, latest[key] === node { latest[key] = nil }
            return node.operation
        }
    }

    private func write(_ value: Value, to key: Target) async {
        do {
            var control: DownloadRecord?
            let data: Data
            if let plans, case .record(let record) = value {
                let small = try await plans.prepare(record, privately: key.isPrivate)
                control = small; data = try Value.record(small).encoded()
            } else { data = try value.encoded() }
            // The vault already deduplicates its sealed states against the session.
            if key.isPrivate { try await commit(key, data) }
            else {
                let digest = Checksum.sha256(data)
                if publicDigests[key] != digest { try await commit(key, data); publicDigests[key] = digest }
            }
            if let control { await plans?.didCommit(control, privately: key.isPrivate) }
            failures[key] = nil
        } catch { failures[key] = value }
    }

    private func drain() async {
        while let operation = take() {
            switch operation {
            case .save(let key, let value): await write(value, to: key)
            case .discard(let key, let done):
                failures[key] = nil; publicDigests[key] = nil
                do {
                    try await commit(key, nil)
                    if case .record(let id, _, let session) = key { await plans?.discard(id, session: session) }
                    done.resume(returning: true)
                }
                catch { done.resume(returning: false) }
            case .flush(let endingPrivateSession, let done):
                for (key, value) in failures { await write(value, to: key) }
                let failed = Set(failures.keys)
                if endingPrivateSession { for key in failed where key.isPrivate { failures[key] = nil }; await plans?.closePrivate() }
                done.resume(returning: failed)
            }
        }
    }
}
