import Foundation
import FileManagerCore

/// What jobs share: how they end, what stops them, and working through many items.
extension AppModel {
    var fileInteractionSession: FileInteractionSession { .init(epoch: epoch, privateMode: inVault) }

    /// Says how a job went: a toast with Undo, or with Review when items failed. Effects on the
    /// screen apply only while the job's library is still the one shown.
    func announce(_ job: FileJob, _ text: String, symbol: String, undo: UUID?) {
        job.outcome = text
        // The window it was started in is gone: another one of the same library says it.
        if windowClosed { center.window(privately: job.privateLibrary)?.announce(job, text, symbol: symbol, undo: undo); return }
        guard job.privateLibrary == inVault else { return }
        if !job.failures.isEmpty {
            showToast(text + ". " + Format.count(job.failures.count, "item") + " could not be completed.", symbol: "exclamationmark.triangle.fill", actionTitle: "Review") { [weak self] in self?.operationsShown = true }
        } else if let undo {
            showToast(text, symbol: symbol, actionTitle: "Undo") { [weak self] in self?.undo(step: undo) }
        } else {
            showToast(text, symbol: symbol)
        }
    }
    /// Highlights an item the job made, if its library is still shown.
    func reveal(_ id: String?, of job: FileJob) {
        guard let id, job.privateLibrary == inVault else { return }
        highlighted = id
    }
    /// Only a lock or a full disk stops a whole job; other errors belong to one item.
    static func stopsJob(_ error: Error) -> Bool {
        if error is CancellationError || (error as? FMError) == .locked { return true }
        if let error = error as? CocoaError, error.code == .fileWriteOutOfSpace { return true }
        if let error = error as? POSIXError, error.code == .ENOSPC { return true }
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        return underlying?.domain == NSPOSIXErrorDomain && underlying?.code == Int(ENOSPC)
    }
    /// Capture object identity at gesture time, not when a queued job is finally admitted.
    func identitiesForAction(_ items: [ExplorerEntry]) -> [String: PublicFileIdentity] {
        var result: [String: PublicFileIdentity] = [:]
        for entry in items {
            guard let path = entry.publicPath else { continue }
            result[path] = entry.publicIdentity ?? (try? publicStore.fileURL(path)).flatMap(PublicFileIdentity.read)
        }
        return result
    }
    static func namedMove(_ entry: ExplorerEntry, to parent: UUID?, named name: String? = nil) throws -> VaultNamedMove {
        guard let id = entry.vaultID, let storage = entry.storage ?? (entry.folder ? id : nil) else { throw FMError.conflict }
        return VaultNamedMove(id: id, expected: .init(parent: entry.parentID, name: entry.name, storageID: storage), parent: parent, name: name ?? entry.name)
    }

    /// Runs a change on 64 items at a time, each time all or none; when that fails, one by one, so that one
    /// bad item never stops the rest. Returns the results of the parts that worked.
    func eachChunk<ID: Sendable, Value: Sendable>(_ ids: [ID], job: FileJob, name: (ID) -> String, committed: @MainActor ([Value]) -> Void = { _ in }, _ body: @MainActor ([ID]) async throws -> [Value]) async throws -> [Value] {
        var results: [Value] = [], start = 0
        while start < ids.count {
            try Task.checkCancellation()
            let chunk = Array(ids[start..<min(ids.count, start + 64)])
            job.step(nil, done: start, of: ids.count)
            do { let values = try await body(chunk); committed(values); results += values }
            catch where chunk.count > 1 && !Self.stopsJob(error) {
                for id in chunk {
                    do { let values = try await body([id]); committed(values); results += values }
                    catch { if Self.stopsJob(error) { throw error }; job.fail(name(id), error) }
                }
            } catch { if Self.stopsJob(error) { throw error }; job.fail(name(chunk[0]), error) }
            start += chunk.count
        }
        return results
    }
    /// The names to report failed private items by.
    static func names(_ items: [ExplorerEntry], trashed: Bool = false) -> (UUID) -> String {
        let names = Dictionary(items.compactMap { item in (trashed ? item.trashedID : item.vaultID).map { ($0, item.name) } }, uniquingKeysWith: { first, _ in first })
        return { names[$0] ?? "Item" }
    }
    nonisolated static func name(of path: String) -> String { (path as NSString).lastPathComponent }
}
