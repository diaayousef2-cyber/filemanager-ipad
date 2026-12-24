import SwiftUI
import FileManagerCore

// Saving: each document only when its own part changed, at most once per its delay, encoded and written off the
// main thread, and never when it is what the disk already holds.

extension BrowserModel {
    func save(_ part: BrowserFilePart = .sessions) {
        if let lead { lead.save(part); return }
        guard !tornDown, privateLibrary || part != .websiteData else { return }
        dirtyParts.insert(part)
        guard !protectedParts.contains(part) else {
            // Once: it stays true for the whole run, and every page visit saves something.
            if protectedNotices.insert(part).inserted {
                told.error = "The saved browser " + part.rawValue + " could not be read, so it is left as it is. Changes made now are kept in memory until the app closes."
            }
            return
        }
        if due[part] == nil { retryCount[part] = nil; due[part] = .now + part.delay }
        schedulePersistence()
    }

    func schedulePersistence() {
        guard !vaultClosing, !tornDown, let next = due.values.min() else { return }
        if let armedDeadline, armedDeadline <= next { return }
        // A one-second bookmark save must not sit behind a slower timer.
        persistence?.cancel()
        armedDeadline = next
        persistence = Task { [weak self] in
            try? await Task.sleep(until: next, clock: .continuous)
            guard let self, !Task.isCancelled else { return }
            self.persistence = nil
            self.armedDeadline = nil
            let now = ContinuousClock.now
            self.write(Set(self.due.filter { $0.value <= now }.keys))
            self.schedulePersistence()
        }
    }

    /// Hands over everything waiting now, without waiting for it.
    func persistSoon() {
        if let lead { lead.persistSoon(); return }
        guard !tornDown else { return }
        persistence?.cancel()
        persistence = nil
        armedDeadline = nil
        if shieldTotal != savedShieldTotal { dirtyParts.insert(.library) }
        write(dirtyParts)
        schedulePersistence()
    }

    /// Writes everything waiting now, and returns once the public files are written (leaving the foreground,
    /// deleting a profile, test checkpoints).
    func persistNow() {
        if let lead { lead.persistNow(); return }
        persistSoon()
        guard !privateLibrary, !tornDown else { return }
        files.finish()
        collectWrites()
    }

    var hasUnsavedChanges: Bool { if let lead { return lead.hasUnsavedChanges }; return !dirtyParts.isEmpty || !writing.isEmpty }

    /// A part as it is now.
    func document(_ part: BrowserFilePart) -> BrowserDocument {
        switch part {
        case .sessions:
            return .sessions(allSessions, selected: lastRegularSession, removed: removedStores.sorted { $0.uuidString < $1.uuidString })
        case .history:
            let regular = Set(sessions.filter { $0.incognito != true }.map(\.id)), incognito = Set(family.flatMap(\.sessions).filter { $0.incognito == true }.map(\.id))
            // While the sessions themselves could not be read, no visit is taken for an orphan.
            return .history(history, keeping: protectedParts.contains(.sessions) ? nil : regular, leaving: incognito)
        case .library:
            var saved = preferences
            saved.shield.totalBlocked = shieldTotal
            return .library(bookmarks, saved, siteSettings)
        case .websiteData: return .websiteData(vaultSiteData)
        }
    }

    func write(_ parts: Set<BrowserFilePart>) {
        if let lead { lead.write(parts); return }
        let parts = parts.intersection(dirtyParts).subtracting(protectedParts)
        guard !parts.isEmpty else { return }
        for part in parts { due[part] = nil; dirtyParts.remove(part) }
        let ordered = BrowserFilePart.allCases.filter(parts.contains)
        if privateLibrary { writeToVault(ordered); return }
        let jobs = ordered.compactMap { part -> BrowserFileWriter.Job? in
            let url: URL
            switch part {
            case .sessions: url = sessionsURL
            case .history: url = historyURL
            case .library: url = libraryURL
            case .websiteData: return nil
            }
            return BrowserFileWriter.Job(part: part, url: url, document: document(part), shieldTotal: shieldTotal, keepsOriginal: keptOriginals.contains(part))
        }
        guard !jobs.isEmpty else { return }
        for job in jobs { writing[job.part, default: 0] += 1 }
        // The app may be on its way to the background: the write finishes first.
        let assertion = UIApplication.shared.beginBackgroundTask(withName: "Browser")
        files.write(jobs) { [weak self] in
            Task { @MainActor in
                self?.collectWrites()
                if assertion != .invalid { UIApplication.shared.endBackgroundTask(assertion) }
            }
        }
    }

    func collectWrites() {
        for outcome in files.take() {
            let part = outcome.job.part
            if let count = writing[part], count > 1 { writing[part] = count - 1 } else { writing[part] = nil }
            if let error = outcome.error { errorDuringSave(part, error: error); continue }
            retryCount[part] = nil
            keptOriginals.remove(part)
            if part == .sessions { sessionsSaved = true; removeWebDataWhenReleased() }
            if part == .library { savedShieldTotal = outcome.job.shieldTotal }
        }
    }

    private func writeToVault(_ parts: [BrowserFilePart]) {
        guard let vault, let vaultSession else { return }
        let previous = vaultWrites
        vaultWrites = Task {
            await previous?.value
            for part in parts {
                do {
                    if part == .websiteData, !(await refreshVaultCookieSnapshots()) {
                        throw FMError.unsupported("WebKit did not finish its cookie snapshot in time. The previous saved copy was kept.")
                    }
                    let total = shieldTotal, snapshot = document(part)
                    // Capture exactly the IDs encoded here, not a potentially newer list
                    // after the vault actor returns. Incognito profiles are never saved.
                    let profiles = part == .sessions ? Set(sessions.filter { $0.incognito != true }.map(\.id)) : nil
                    let data = try await BackgroundWork.run { try snapshot.encoded() }
                    try await vault.saveBrowserState(data, part: part, session: vaultSession)
                    if let profiles, !tornDown { savedPrivateProfiles = profiles }
                    retryCount[part] = nil
                    if part == .library { savedShieldTotal = total }
                } catch {
                    errorDuringSave(part, error: error)
                }
            }
        }
    }

    func errorDuringSave(_ part: BrowserFilePart, error: Error) {
        dirtyParts.insert(part)
        told.error = "The browser could not save its data: " + error.localizedDescription
        // Keep changes in RAM. A temporary file-protection or filesystem error
        // gets three bounded attempts, not a silent drop or a permanent write loop.
        guard !vaultClosing, !tornDown, (error as? FMError) != .tooLarge, due[part] == nil else { return }
        let attempts = retryCount[part, default: 0], delays = [2, 8, 30]
        guard attempts < delays.count else { return }
        retryCount[part] = attempts + 1
        due[part] = .now + .seconds(delays[attempts])
        schedulePersistence()
    }

    /// Leaving the browser or the app: media stops, and what changed is saved.
    func suspend() {
        guard !vaultClosing, !tornDown else { return }
        for view in views.values { view.pauseAllMediaPlayback(completionHandler: nil) }
        root.readingList?.notePositions()
        if UIApplication.shared.applicationState == .background { persistNow() } else { persistSoon() }
    }

    /// Drops history older than the chosen retention (checked at most every ten minutes).
    func expireHistory(force: Bool = false) {
        guard let interval = preferences.historyRetention.interval, force || Date().timeIntervalSince(lastExpiry) > 600 else { return }
        lastExpiry = Date()
        if history.expire(before: Date().addingTimeInterval(-interval)) { save(.history) }
    }
}
