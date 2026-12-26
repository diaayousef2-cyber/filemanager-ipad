import SwiftUI
import FileManagerCore

/// Transfers between the public area and the private library: public items encrypted into a
/// private folder, private items decrypted into the Public folder. Each runs from a journal in
/// the private library (see `VaultCrossing.swift`): it can pause, stops safely when the library
/// locks or the app ends, and is offered again (Resume or Cancel) the next time the library opens.
extension AppModel {
    /// Plans and runs a transfer of `items` (all from the other side of `target`).
    func startCrossing(_ items: [ExplorerEntry], to target: FolderTarget, copy: Bool, destination: String) {
        guard let session = privateAlbumSession else { return }
        let publicSources = identitiesForAction(items)
        let intoVault: Bool
        if case .vaultFolder = target { intoVault = true } else { intoVault = false }
        let verb = intoVault ? (copy ? "Encrypting a copy of " : "Moving ") : (copy ? "Decrypting a copy of " : "Moving ")
        let title = verb + (items.count == 1 ? "“" + items[0].name + "”" : Format.count(items.count, "item")) + " to “" + destination + "”"
        let job = FileJob(title: title, symbol: intoVault ? "lock.doc" : "lock.open", privateLibrary: true, weight: .heavy)
        runCrossingJob(job, movesOut: !intoVault && !copy) {
            switch target {
            case .vaultFolder(let parent):
                return try await self.vault.planIntoVault(PublicStore.topLevel(items.compactMap(\.publicPath)), publicRoot: self.publicStore.root,
                                                          parent: parent, copy: copy, destination: destination, expectedSources: publicSources, session: session)
            case .publicFolder(let folder):
                var expected: [UUID: VaultMoveLocation] = [:]
                for item in items {
                    let selected = try Self.namedMove(item, to: nil)
                    expected[selected.id] = selected.expected
                }
                return try await self.vault.planIntoPublic(items.compactMap(\.vaultID), folder: folder, copy: copy, destination: destination,
                                                           expectedSources: expected, session: session)
            }
        }
        if !copy, let clipboard, Set(clipboard.entries.map(\.id)).isSubset(of: Set(items.map(\.id))) { self.clipboard = nil }
        selecting = false
    }

    /// Runs a transfer as a job: `plan` makes its journal (a new transfer), or `job.crossingID`
    /// names an existing one. Pause keeps the journal; Cancel removes it, keeping what arrived.
    func runCrossingJob(_ job: FileJob, movesOut: Bool, plan: (@MainActor () async throws -> UUID)? = nil) {
        let token = epoch, session = privateAlbumSession
        installCrossingControls(job, movesOut: movesOut)
        operations.start(job, body: { job in
            guard token == self.epoch, self.inVault else { throw CancellationError() }
            let id: UUID
            if let existing = job.crossingID { id = existing }
            else {
                guard let plan else { return }
                job.step("Preparing…", done: 0, of: 0)
                id = try await plan(); job.crossingID = id
            }
            let result: CrossingResult
            do { result = try await self.vault.runCrossing(id, publicRoot: self.publicStore.root) { progress in job.report(progress) } }
            catch {
                // Earlier batches may already be durable even if the next one stopped.
                if movesOut { await self.reconcilePrivateOpenItems(session: session) }
                throw error
            }
            if movesOut { await self.reconcilePrivateOpenItems(session: session) }
            // One pass over resume/album/dock references, not one full pass and save per path.
            if !result.removedSources.isEmpty {
                self.retirePublicOpenItems(Set(result.removedSources))
                // A folder/name can already have been filled again before the
                // crossing reports. Don't remove the replacement's public metadata.
                do { try await self.retirePublicReferences(for: result.removedSources) }
                catch { job.fail("Albums and playback positions", error) }
            }
            try Task.checkCancellation()
            guard token == self.epoch, self.inVault else { throw CancellationError() }
            job.flushProgress()
            for failure in result.failures { job.fail(failure) }
            let verb = job.title.hasPrefix("Moving") ? "Moved " : job.symbol == "lock.doc" ? "Encrypted " : "Decrypted "
            self.reveal(result.vaultItems.last?.uuidString ?? result.publicPaths.last, of: job)
            // Some failures describe folder attributes rather than a failed file transfer;
            // subtracting every warning would undercount otherwise successful files.
            self.announce(job, job.failures.isEmpty ? verb + Format.count(job.completed, "file") : "Transfer finished with issues",
                          symbol: "checkmark.circle.fill", undo: nil)
        }, ended: { [weak self] job, error in
            guard let self else { return }
            // A transfer whose library locked leaves no trace here; its journal waits for the next unlock.
            if !self.inVault || token != self.epoch { self.operations.remove(job); return }
            if error is CancellationError {
                if job.state == .paused { self.showToast("Transfer paused", symbol: "pause.circle") }
                else { job.discardAction?() }
            } else if let error {
                if job.crossingID != nil {
                    job.markPaused()
                    self.notice = "The transfer stopped: " + FileJob.message(error) + " It can be resumed from Operations."
                } else {
                    // The selection failed validation before there was a journal to resume.
                    self.notice = "The transfer did not start: " + FileJob.message(error)
                }
            }
            self.refreshSoon()
            self.center.everyWindow { if $0 !== self { $0.refreshSoon() } }
        })
    }

    /// Lists the open library's unfinished transfers as paused jobs and offers to resume them.
    func offerInterruptedCrossings() async {
        let token = epoch
        let pending = await vault.crossings()
        guard token == epoch, inVault else { return }
        let listed = Set(operations.jobs.compactMap(\.crossingID))
        var offered: [FileJob] = []
        for crossing in pending where !listed.contains(crossing.id) {
            let subject = crossing.topLevelCount == 1 ? "“" + crossing.firstName + "”" : Format.count(crossing.topLevelCount, "item")
            let verb = crossing.copy ? (crossing.direction == .intoVault ? "Encrypting a copy of " : "Decrypting a copy of ") : "Moving "
            let job = FileJob(title: verb + subject + " to “" + crossing.destination + "”", symbol: crossing.direction == .intoVault ? "lock.doc" : "lock.open",
                              privateLibrary: true, weight: .heavy)
            job.crossingID = crossing.id
            job.restore(crossing.progress)
            job.markPaused()
            installCrossingControls(job, movesOut: crossing.direction == .intoPublic && !crossing.copy)
            operations.list(job)
            offered.append(job)
        }
        guard !offered.isEmpty else { return }
        let text = offered.count == 1 ? "A transfer did not finish." : "\(offered.count) transfers did not finish."
        showToast(text + " Nothing was lost.", symbol: "arrow.clockwise.circle", actionTitle: "Resume") { [weak self] in
            guard self != nil else { return }
            for job in offered where job.state == .paused { job.resumeAction?() }
        }
    }
    /// Resume and Cancel for a paused job that is not running yet.
    private func installCrossingControls(_ job: FileJob, movesOut: Bool) {
        // The shared Operations list outlives this model; an open window of the
        // *same* vault session owns the answer when the original window has closed.
        let session = privateAlbumSession, center = center
        job.resumeAction = { [weak center, weak job] in
            guard let center, let session, let job, job.state == .paused, !job.discardingCrossing, let id = job.crossingID,
                  center.operations.jobs.contains(where: { $0 === job }),
                  let owner = center.openWindows.first(where: { $0.inVault && $0.privateAlbumSession == session }) else { return }
            center.operations.remove(job)
            let next = FileJob(title: job.title, symbol: job.symbol, privateLibrary: true, weight: .heavy)
            next.crossingID = id
            next.restore(CrossingProgress(bytesDone: job.bytesDone, bytesTotal: job.bytesTotal, itemsDone: job.completed, itemsTotal: job.total))
            owner.runCrossingJob(next, movesOut: movesOut)
        }
        job.discardAction = { [weak center, weak job] in
            guard let center, let session, let job, center.operations.jobs.contains(where: { $0 === job }),
                  center.openWindows.contains(where: { $0.inVault && $0.privateAlbumSession == session }) else { return }
            guard let id = job.crossingID else { center.operations.remove(job); return }
            guard job.beginCrossingDiscard() else { return }
            // The accepted command belongs to the shared queue, not a transient scene.
            Task { @MainActor in
                defer { job.endCrossingDiscard() }
                guard center.operations.jobs.contains(where: { $0 === job }) else { return }
                do {
                    try await center.vault.cancelCrossing(id, publicRoot: center.publicStore.root, session: session)
                    center.operations.remove(job)
                    let owner = center.openWindows.first { $0.inVault && $0.privateAlbumSession == session }
                    owner?.showToast("Transfer cancelled. Items that already arrived stay.", symbol: "xmark.circle")
                    owner?.refreshSoon()
                } catch {
                    // The journal could not be retired; its row stays paused and retryable.
                    let owner = center.openWindows.first { $0.inVault && $0.privateAlbumSession == session }
                    owner?.notice = FileJob.message(error)
                }
            }
        }
    }
}

extension CrossingProgress {
    init(bytesDone: Int64, bytesTotal: Int64, itemsDone: Int, itemsTotal: Int) {
        self.init()
        self.bytesDone = bytesDone; self.bytesTotal = bytesTotal; self.itemsDone = itemsDone; self.itemsTotal = itemsTotal
    }
}
