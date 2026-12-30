import Foundation
import FileManagerCore

/// What a job has changed so far. It becomes one step of Undo however the job ends: finished, stopped in the
/// middle, or out of space. A private step is dropped once its library has locked.
@MainActor final class UndoLedger {
    private let model: AppModel
    private let action: String
    private let origin: FileInteractionSession
    private var changes: [ReversibleChange] = []
    private(set) var witnesses: [String: PublicFileIdentity] = [:]
    private var step: UUID?
    private var closed = false
    init(_ model: AppModel, _ action: String) { self.model = model; self.action = action; origin = JobContext.job?.origin ?? model.fileInteractionSession }

    /// The library the job began in is still the one it belongs to.
    var valid: Bool { !origin.privateMode || model.fileInteractionSession == origin }

    func add(_ change: ReversibleChange) { if !change.isEmpty { changes.append(change) } }
    /// Neighbours of one kind are one change, which is undone in one go.
    static func joined(_ changes: [ReversibleChange]) -> [ReversibleChange] {
        var result: [ReversibleChange] = [], at = 0
        while at < changes.count {
            var paths: [String] = [], tones: [ReversibleChange.PublicTone] = [], pairs: [ReversibleChange.PathPair] = [], privateItems: [VaultUndoReceipt] = [], next = at
            switch changes[at] {
            case .publicAdded:
                while next < changes.count, case .publicAdded(let more) = changes[next] { paths += more; next += 1 }
                result.append(.publicAdded(paths))
            case .publicMoved:
                while next < changes.count, case .publicMoved(let more) = changes[next] { pairs += more; next += 1 }
                result.append(.publicMoved(pairs))
            case .vaultAdded:
                while next < changes.count, case .vaultAdded(let more) = changes[next] { privateItems += more; next += 1 }
                result.append(.vaultAdded(privateItems))
            case .publicToned:
                while next < changes.count, case .publicToned(let more) = changes[next] { tones += more; next += 1 }
                result.append(.publicToned(tones))
            default: result.append(changes[at]); next += 1
            }
            at = next
        }
        return result
    }
    /// A public item that exists now, perhaps in the place of one that went to Recently Deleted.
    func added(_ receipt: PublicPublication) {
        if let retired = receipt.displacedTrash { add(.publicTrashed([retired])) }
        witnesses[receipt.path] = receipt.identity
        add(.publicAdded([receipt.path]))
    }
    func moved(_ path: String, _ receipt: PublicPublication) {
        if let retired = receipt.displacedTrash { add(.publicTrashed([retired])) }
        guard path != receipt.path else { return }
        witnesses[receipt.path] = receipt.identity
        add(.publicMoved([.init(from: path, to: receipt.path)]))
    }
    func renamed(_ pairs: [ReversibleChange.PathPair], identities: [String: PublicFileIdentity]) {
        for pair in pairs { witnesses[pair.to] = identities[pair.from] }
        add(.publicRenamed(pairs))
    }
    func toned(_ path: String, _ identity: PublicFileIdentity, from: String?, to: String?) {
        witnesses[path] = identity
        add(.publicToned([.init(path: path, from: from, to: to)]))
    }
    func added(_ receipts: ImportReceipts) {
        let all = receipts.snapshot()
        add(.vaultAdded(all.vault))
        for file in all.files { added(file) }
    }
    /// Makes the step, once. Nil when there is nothing to undo.
    @discardableResult func record() -> UUID? {
        guard !closed else { return step }
        closed = true
        if valid { step = model.recordUndo(action, privateLibrary: origin.privateMode, Self.joined(changes), publicIdentities: witnesses) }
        return step
    }
}

/// Told which items a job made (paths, or private identifiers), also after it stopped halfway. What it changes
/// itself becomes part of the job's Undo.
typealias JobReceiver = @MainActor ([String], [String: PublicFileIdentity]) async -> [ReversibleChange]

extension AppModel {
    /// Hands over what arrived and closes the ledger. `kept` is true when the receiver did something with it.
    func settle(_ ledger: UndoLedger, arrived: [String], _ arrival: JobReceiver?) async -> (undo: UUID?, kept: Bool) {
        var kept = false
        if let arrival, !arrived.isEmpty, ledger.valid {
            // The items are there, whether or not the job was cancelled meanwhile.
            let changes = await Task { await arrival(arrived, ledger.witnesses) }.value
            for change in changes { ledger.add(change); kept = kept || !change.isEmpty }
        }
        return (ledger.record(), kept)
    }
}
