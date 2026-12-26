import Foundation
import FileManagerCore

// What a person can do with a download.
extension DownloadCenter {
    func pause(_ id: UUID) {
        guard var record = records[id] else { return }
        index[id]?.nextAdmission = false
        record.paused = true; record.retryAt = nil
        suspended.remove(id)
        records[id] = record
        requeue.remove(id)
        if let task = running[id]?.task { task.cancel() }
        else { update(id) { $0.state = .paused; $0.speed = 0; $0.wait = nil }; save(id) }
    }
    func resume(_ id: UUID) { resume([id]) }
    func resume(_ ids: [UUID]) {
        for id in ids { makeReady(id) }
        drain()
    }
    func makeReady(_ id: UUID) {
        index[id]?.nextAdmission = false
        guard var record = records[id] else { return }
        if running[id] != nil {
            // Paused a moment ago and still stopping: it goes on as soon as it has.
            if record.paused { record.paused = false; records[id] = record; requeue.insert(id); save(id) }
            return
        }
        record.paused = false; record.failure = nil; record.retryAt = nil; record.attempts = nil; record.wantsLogin = nil
        if record.expired { record.expired = false; if record.extraction != nil { record.replan = true } else if record.lookup != nil, record.capture == nil { record.looked = nil } }
        // A new link that led to another file: go on looking with the present one.
        if record.changed { record.changed = false }
        records[id] = record
        suspended.remove(id)
        update(id) { $0.state = .queued; $0.wantsLogin = false; $0.missingParts = false; $0.wrongSum = false; if $0.stream == false { $0.detail = nil } }
        save(id)
    }
    func pause(_ ids: [UUID]) { ids.forEach { pause($0) } }
    func pauseAll(privately: Bool? = nil) { for item in visible(privately: privately ?? vaultOpen) where item.state.active || item.state == .queued { pause(item.id) } }
    func resumeAll(privately: Bool? = nil) { resume(visible(privately: privately ?? vaultOpen).filter { $0.state == .paused || $0.state.needsAttention }.map(\.id)) }
    /// Ends a live recording and saves what was recorded.
    func stopRecording(_ id: UUID) {
        running[id]?.recording?.finish()
        update(id) { $0.detail = "Stopping…" }
    }

    /// Starts over from nothing (after the file changed on the server).
    func restart(_ id: UUID) {
        guard var record = records[id] else { return }
        guard record.webKitResponse != true else { tell("Start a new download from the original page. Its one-time request cannot be replayed.", about: index[id]?.item.isPrivate == true); return }
        let previous = running[id]?.task
        requeue.remove(id); fromZero.remove(id); linkTries[id] = nil
        previous?.cancel()
        let privately = index[id]?.item.isPrivate ?? false, before = index[id]?.item.state
        update(id) { $0.state = .preparing; $0.speed = 0; $0.wait = nil; $0.detail = "Starting over…" }
        Task {
            await previous?.value
            guard records[id] != nil, running[id] == nil, !privately || vaultOpen else { return }
            if !privately, FileManager.default.fileExists(atPath: writer.folder(id).appendingPathComponent("publish-" + id.uuidString + ".json").path) {
                // Its file is saved, or about to be: that is finished, not fetched again.
                resume(id)
                return
            }
            guard await writer.discard(id, privately: privately, session: record.ownerSession) else {
                tell("The download could not be reset. Try again.", about: privately)
                // It may have been running then: it is not now.
                if let before { update(id) { $0.state = before.active || before == .queued ? .paused : before; $0.detail = nil } }
                return
            }
            guard records[id] != nil, running[id] == nil, !privately || vaultOpen else { return }
            if record.kind == .file, record.extraction == nil {
                var fresh = FileCheckpoint(url: record.source, name: record.name)
                fresh.mirrors = record.file?.mirrors
                record.file = fresh
            } else { record.file = nil }
            if record.capture != nil { record.capture = CaptureState(expected: record.capture?.expected) } else if record.lookup != nil { record.looked = nil; record.kind = .stream; record.file = nil }
            record.plan = nil; record.planReference = nil; record.stream = nil; record.paused = false; record.failure = nil; record.expired = false; record.changed = false
            record.finalForm = nil; record.finalShifts = nil; record.terminalItem = nil; record.terminalBytes = nil
            record.retryAt = nil; record.attempts = nil; record.uncheckedSum = nil; record.partial = nil
            records[id] = record
            update(id) { $0.state = .queued; $0.received = 0; $0.total = nil; $0.fraction = nil; $0.pieces = nil; $0.detail = nil; $0.wrongSum = false; $0.missingParts = false }
            save(id)
            drain()
        }
    }

    /// Removes a download from the list; unfinished data is deleted, a saved file is kept.
    func remove(_ id: UUID) { remove([id]) }
    func remove(_ ids: [UUID]) {
        var gone = Set<UUID>(), receiptsChanged = false
        for id in ids {
            guard let item = index[id]?.item else { continue }
            gone.insert(id)
            let session = records[id]?.ownerSession ?? activeVaultSession
            let previous = running[id]?.task
            previous?.cancel()
            requeue.remove(id)
            externalCancels.removeValue(forKey: id)?()
            let retained = unreadablePartials.remove(id) != nil
            let unfinished = records.removeValue(forKey: id) != nil || retained
            forget(id)
            if refreshing == id { refreshing = nil }
            if unfinished {
                let removal = Task {
                    await previous?.value
                    if !(await writer.discard(id, privately: item.isPrivate, session: session)) { tell("The unfinished download could not be removed from storage.", about: item.isPrivate) }
                    privateRemovals[id] = nil
                }
                if item.isPrivate { privateRemovals[id] = removal }
            }
            if !item.isPrivate, receipts.contains(where: { $0.id == id }) { receipts.removeAll { $0.id == id }; receiptsChanged = true }
        }
        drop(gone)
        if receiptsChanged { saveReceipts() }
        updateTicker()
    }
    /// What memory (and the Keychain) hold for a download that is over.
    func forget(_ id: UUID) {
        initialCookies[id] = nil; limiters[id] = nil; fromZero.remove(id); linkTries[id] = nil; forgetFound(id)
        if index[id]?.item.isPrivate != true { secrets.delete(id) }
    }
    func clearFinished(privately: Bool? = nil) { remove(visible(privately: privately ?? vaultOpen).filter { $0.state == .completed }.map(\.id)) }

    // MARK: Changing one

    /// Bytes a second for this download alone (nil: only the common limit). Works at once.
    func setSpeedLimit(_ rate: Int64?, for id: UUID) {
        guard records[id] != nil else { return }
        records[id]?.speedLimit = rate
        limiters[id]?.rate = rate ?? 0
        update(id) { $0.speedLimit = rate }
        save(id)
    }
    /// Takes effect at once: the download is stopped and goes on where it was.
    func setConnections(_ count: Int?, for id: UUID) {
        guard let record = records[id], record.connections != count else { return }
        records[id]?.connections = count
        update(id) { $0.connectionChoice = count }
        save(id)
        if let task = running[id]?.task { requeue.insert(id); task.cancel() }
    }
    func setAfterwards(_ action: DownloadAfterwards, for id: UUID) {
        guard let record = records[id], (record.afterwards ?? .nothing) != action else { return }
        records[id]?.afterwards = action == .nothing ? nil : action
        update(id) { $0.afterwards = action }
        save(id)
    }
    /// Renames an unfinished download; the server's own name no longer replaces it.
    func rename(_ id: UUID, to name: String) {
        guard var record = records[id] else { return }
        let clean = record.kind == .stream ? Self.streamName(name) : DownloadPolicy.filename(name, mime: nil)
        record.name = clean; record.title = record.kind == .stream ? clean : record.title; record.file?.name = clean; record.fixedName = true
        records[id] = record
        update(id) { $0.name = clean }
        save(id)
    }
    /// A name and password for a server that asks for them.
    func signIn(_ login: DownloadLogin, for id: UUID) {
        guard let record = records[id] else { return }
        var value = record.secrets ?? (index[id]?.item.isPrivate == false ? secrets.load(id) : nil) ?? DownloadSecrets()
        value.login = login; value.loginOrigin = record.source
        records[id]?.secrets = value
        if index[id]?.item.isPrivate != true { secrets.save(value, for: id) }
        resume(id)
    }
    /// Keeps a file whose checksum is wrong.
    func keepAnyway(_ id: UUID) {
        guard records[id] != nil else { return }
        records[id]?.uncheckedSum = true
        resume(id)
    }
    /// Goes on without the parts the server has lost.
    func skipMissingParts(_ id: UUID) {
        guard records[id] != nil else { return }
        records[id]?.acceptGaps = true
        resume(id)
    }
    /// Saves what has arrived of a video and ends the download there.
    func saveWhatArrived(_ id: UUID) {
        // The row knows what is there now; the record of a running download is some seconds old.
        guard records[id]?.kind == .stream, let item = index[id]?.item, item.received > 0 else { return }
        records[id]?.partial = true; records[id]?.paused = false; records[id]?.failure = nil; records[id]?.expired = false
        if let task = running[id]?.task { requeue.insert(id); task.cancel() }
        else { update(id) { $0.state = .queued }; save(id); drain() }
    }

    // MARK: New links

    /// The next media the person picks gives this download its new address.
    func beginRefresh(_ id: UUID) { refreshing = id; tell("Play or pick the file again on its page; the download continues with the new link.", about: index[id]?.item.isPrivate == true) }

    func isRefreshing(session: UUID, privately: Bool) -> Bool {
        guard let id = refreshing else { return false }
        return records[id]?.session == session && index[id]?.item.isPrivate == privately
    }

    /// Gives an expired download a new address. Returns its id, or nil when no refresh was pending.
    func consumeRefresh(_ url: URL, page: URL?, userAgent: String?, session: UUID, privately: Bool) -> UUID? {
        guard let id = refreshing, let record = records[id] else { refreshing = nil; return nil }
        guard index[id]?.item.isPrivate == privately, record.session == session else { return nil }
        refreshing = nil
        if let page { records[id]?.page = page }
        if let userAgent { records[id]?.userAgent = userAgent }
        relink(id, to: url)
        return id
    }
    /// Continues with another address of the same file. The bytes stay: their strong identity or every retained byte is checked against the new
    /// place first, and a different file is refused.
    func relink(_ id: UUID, to url: URL) {
        guard var record = records[id], HTTPPolicy.allowed(url) else { notice = "Enter a valid HTTP or HTTPS address."; return }
        if record.asked == nil { record.asked = record.source }
        record.source = url
        record.expired = false; record.failure = nil; record.paused = false; record.changed = false; record.retryAt = nil; record.attempts = nil; record.wantsLogin = nil
        if record.kind == .file { record.file?.relink(url); if record.extraction != nil { record.extraction = nil } } else { record.replan = true }
        records[id] = record
        update(id) { $0.source = url; $0.wantsLogin = false; $0.detail = nil }
        tell("Continuing “\(record.name)” with the new link.", about: index[id]?.item.isPrivate == true)
        save(id)
        if let task = running[id]?.task { newLinks[id] = url; requeue.insert(id); task.cancel() }
        else { update(id) { $0.state = .queued }; drain() }
    }
    /// Another place that has the same file; used when the present one stops working.
    func addMirror(_ url: URL, to id: UUID) {
        guard HTTPPolicy.allowed(url), records[id]?.kind == .file, records[id]?.file != nil, records[id]?.source != url else { return }
        var mirrors = records[id]?.file?.mirrors ?? []
        guard !mirrors.contains(url), mirrors.count < 16 else { return }
        mirrors.append(url)
        records[id]?.file?.mirrors = mirrors
        save(id)
    }
}
