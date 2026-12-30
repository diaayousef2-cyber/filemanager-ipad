import Foundation
import FileManagerCore

// Leaving and returning, opening and locking the private library.
extension DownloadCenter {
    /// The app is leaving the screen: downloads keep going for the time iPadOS grants.
    func enteredBackground() {
        inForeground = false
        if toldActive { activity?(true) }
        if !hasBackgroundWork { admissionsSuspended = true }
    }

    /// backgroundTimeRemaining can briefly report an unbounded estimate. A
    /// real budget retains 3–8 seconds for storage, without an idle polling timer.
    nonisolated static func backgroundCheckpointDelay(_ remaining: TimeInterval) -> TimeInterval {
        guard remaining.isFinite, remaining >= 0, remaining <= 600 else { return 15 }
        return max(0, remaining - min(8, max(3, remaining / 4)))
    }
    /// Background time is over: save where everything is; it resumes on return.
    func suspend() {
        admissionsSuspended = true
        for (id, run) in running {
            suspended.insert(id)
            run.task.cancel()
        }
    }
    /// Called early while the lease still has a write budget. Waiting here
    /// suspends Swift tasks, never blocks the main thread or expiration handler.
    func checkpointForBackground() async {
        let active = running.values.map(\.task)
        suspend()
        for task in active { if Task.isCancelled { return }; await task.value }
        if !Task.isCancelled { _ = await writer.flush() }
    }

    func flushIfBackgroundIdle() {
        guard !inForeground, !hasBackgroundWork, onBackgroundIdle != nil, idleFlush == nil else { return }
        idleFlush = Task { [weak self] in
            guard let self else { return }
            _ = await writer.flush()
            if !Task.isCancelled {
                idleFlush = nil
                if !inForeground, !hasBackgroundWork { onBackgroundIdle?() }
            }
        }
    }

    func becameActive() {
        idleFlush?.cancel(); idleFlush = nil
        inForeground = true; admissionsSuspended = false
        if toldActive { activity?(true) }
        for id in suspended {
            guard let record = records[id], !record.paused,
                  let item = index[id]?.item, !item.isPrivate || vaultOpen else { continue }
            suspended.remove(id)
            // The old cancellation may not have unwound yet. Queue its next
            // run in fail(), instead of silently leaving the item paused.
            if running[id] != nil { requeue.insert(id) } else { resume(id) }
        }
        drain()
    }

    /// The private library opened: its unfinished downloads come back (paused ones stay paused).
    func openPrivate() async {
        let epoch = UUID()
        privateEpoch = epoch; activeVaultSession = nil; vaultOpen = false
        guard let session = try? await vault.metadataSession(), privateEpoch == epoch else { return }
        activeVaultSession = session; vaultOpen = true
        summarize()
        restoringPrivate?.cancel(); restoringPrivate = nil
        let settingsData = await vault.downloadSettings()
        guard privateEpoch == epoch else { return }
        let chosen = settingsData.flatMap { try? JSONDecoder().decode(VaultDownloadSettings.self, from: $0) }?.folder
        var name = "Downloads"
        if let chosen, let item = try? await vault.item(chosen), item.folder { name = item.name }
        guard privateEpoch == epoch else { return }
        vaultFolder = (chosen, name)
        guard let index = await vault.transferStateIndex(), privateEpoch == epoch else { return }
        // Decrypt/decode one checkpoint at a time. Holding all the raw JSONs
        // alongside every decoded plan could otherwise consume many gigabytes.
        let store = vault
        let restore = Task.detached(priority: .utility) { () -> ([DownloadRecord], unreadable: [UUID]) in
            let decoder = RecordCoding.decoder
            var restored: [DownloadRecord] = [], unreadable: [UUID] = []
            for id in index.ids {
                let data = await store.transferState(id, session: index.session)
                guard !Task.isCancelled else { return ([], []) }
                guard let data, var record = try? decoder.decode(DownloadRecord.self, from: data), record.id == id else { unreadable.append(id); continue }
                record.ownerSession = index.session; restored.append(record)
            }
            return (restored, unreadable)
        }
        restoringPrivate = restore
        let (restored, unreadable) = await restore.value
        guard privateEpoch == epoch, vaultOpen else { return }
        restoringPrivate = nil
        var rows: [DownloadItem] = []
        // One added since the library opened may have finished while the others were read.
        for record in restored where records[record.id] == nil && entry(record.id) == nil {
            records[record.id] = record
            lastPlace = max(lastPlace, record.place)
            rows.append(Self.item(for: record, privately: true))
        }
        for id in unreadable where records[id] == nil && entry(id) == nil { unreadablePartials.insert(id); rows.append(Self.unreadable(id, privately: true)) }
        insert(rows)
        drain()
    }

    /// The private library is locking: its downloads stop and are saved (sealed) before it closes.
    func closePrivate() async {
        // Stop admitting new private jobs before waiting on cancelled ones.
        // Their completion callbacks call drain(), including during this wait.
        vaultOpen = false; privateEpoch = UUID(); activeVaultSession = nil
        // Nothing of it stays in a badge or a row while its downloads are being sealed.
        summarize()
        let restore = restoringPrivate
        restoringPrivate = nil; restore?.cancel()
        let privateIDs = Set(entries.filter { $0.item.isPrivate }.map(\.id)).union(running.compactMap { $0.value.privately ? $0.key : nil })
        for id in privateIDs { externalCancels.removeValue(forKey: id)?() }
        let removals = Array(privateRemovals.values)
        // Stopped by the lock, not by the person: they continue when the library opens again.
        let stopping = privateIDs.compactMap { id -> Task<Void, Never>? in
            guard let task = running[id]?.task else { return nil }
            suspended.insert(id); task.cancel()
            return task
        }
        for task in stopping { await task.value }
        for task in removals { await task.value }
        if let restore { _ = await restore.value }
        await writer.flush(endingPrivateSession: true)
        // What was said about these downloads is not for the list that shows next.
        notice = nil; shown = nil
        for id in privateIDs { externalOwners[id] = nil; externalPlaces[id] = nil; records[id] = nil; unreadablePartials.remove(id); initialCookies[id] = nil; limiters[id] = nil; forgetFound(id); suspended.remove(id); selections[id] = nil; fromZero.remove(id); linkTries[id] = nil }
        drop(privateIDs)
        if let refreshing, privateIDs.contains(refreshing) { self.refreshing = nil }
        vaultFolder = nil
        updateTicker()
        drain()
    }
}
