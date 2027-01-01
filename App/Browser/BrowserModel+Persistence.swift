import SwiftUI
import FileManagerCore

// Saving: each document only when its own part changed. The shared `ChangePool` says when: an action of the owner is
// written when it is complete, what a page changes by itself a moment after it is quiet. Encoded and written off the
// main thread, and never when it is what the disk already holds.

extension BrowserModel {
    /// Changes that count by themselves (a title, a visit) wait for the next change that matters, or so long.
    static let aside = ChangePace.within(60)
    /// The history can be a megabyte: it is not written for every page. Leaving the app or the browser does not wait.
    static let visits = ChangePace.within(300)
    /// Which tab is chosen, and where a tab is going: tabs are gone through quickly, and a page that arrives is saved anyway.
    static let choices = ChangePace.within(12)
    /// A page that keeps changing its title (a counter, a clock) must not write the same files again and again.
    static let titles = ChangePace.within(900)

    func save(_ part: BrowserFilePart = .sessions, _ pace: ChangePace = .action) {
        if let lead { lead.save(part, pace); return }
        guard !tornDown, privateLibrary || part != .websiteData else { return }
        dirtyParts.insert(part)
        guard !protectedParts.contains(part) else {
            // Once: it stays true for the whole run, and every page visit saves something.
            if protectedNotices.insert(part).inserted {
                told.error = "The saved browser " + part.rawValue + " could not be read, so it is left as it is. Changes made now are kept in memory until the app closes."
            }
            return
        }
        // What could not be written is tried at its own times, not again with every change.
        schedule(part, retryCount[part] == nil ? pace : Self.aside)
    }

    private func document(inPool part: BrowserFilePart) -> ChangePool.Document { .init(self, part.rawValue) }
    private func schedule(_ part: BrowserFilePart, _ pace: ChangePace) {
        guard !vaultClosing, !tornDown else { return }
        ChangePool.shared.changed(document(inPool: part), pace) { [weak self] in self?.write([part]) }
    }
    /// The library closes, or the browser ends: from here on it is written only when it is told to.
    func stopSaving() { for part in BrowserFilePart.allCases { ChangePool.shared.forget(document(inPool: part)) } }

    /// Hands over everything waiting now, without waiting for it.
    func persistSoon() {
        if let lead { lead.persistSoon(); return }
        guard !tornDown else { return }
        write(dirtyParts, now: true)
    }

    /// Writes everything waiting now, and returns once the public files are written (leaving the foreground,
    /// deleting a profile, test checkpoints).
    func persistNow() {
        if let lead { lead.persistNow(); return }
        // Not each time the browser is left: bookmarks and settings would be written again for a number alone.
        if !tornDown, shieldTotal != savedShieldTotal { dirtyParts.insert(.library) }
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
            return .sessions(allSessions.map { session in var session = session; session.tabs = Self.chained(session.tabs, through: common.closedLinks); return session }, selected: lastRegularSession, removed: removedStores.sorted { $0.uuidString < $1.uuidString })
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

    /// - Parameter now: also what could wait a little longer.
    func write(_ parts: Set<BrowserFilePart>, now: Bool = false) {
        if let lead { lead.write(parts, now: now); return }
        let parts = parts.intersection(dirtyParts).subtracting(protectedParts)
        guard !parts.isEmpty else { return }
        for part in parts { ChangePool.shared.forget(document(inPool: part)); dirtyParts.remove(part) }
        let ordered = BrowserFilePart.allCases.filter(parts.contains)
        if privateLibrary { writeToVault(ordered, now: now); return }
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

    private func writeToVault(_ parts: [BrowserFilePart], now: Bool) {
        guard let vault, let vaultSession else { return }
        let previous = vaultWrites
        vaultWrites = Task {
            await previous?.value
            for part in parts {
                do {
                    if part == .websiteData {
                        if await refreshVaultCookieSnapshots() { cookieMisses = 0 } else {
                            cookieMisses += 1
                            // A page that is still setting cookies is no failure: they are read again when it is quiet.
                            guard !vaultClosing, cookieMisses < 5 else {
                                throw FMError.unsupported("WebKit did not finish its cookie snapshot in time. The previous saved copy was kept.")
                            }
                            dirtyParts.insert(part); schedule(part, .within(2)); continue
                        }
                        if !now, !vaultClosing, let wait = websiteDataWait { dirtyParts.insert(part); schedule(part, .within(wait)); continue }
                    }
                    let total = shieldTotal, snapshot = document(part)
                    // Capture exactly the IDs encoded here, not a potentially newer list
                    // after the vault actor returns. Incognito profiles are never saved.
                    let profiles = part == .sessions ? Set(sessions.filter { $0.incognito != true }.map(\.id)) : nil
                    let marks = part == .websiteData ? vaultSiteData.marks : nil
                    let data = try await BackgroundWork.run { try snapshot.encoded() }
                    try await vault.saveBrowserState(data, part: part, session: vaultSession)
                    if let profiles, !tornDown { savedPrivateProfiles = profiles }
                    retryCount[part] = nil
                    if part == .library { savedShieldTotal = total }
                    if let marks { websiteDataWritten = (marks, ProcessInfo.processInfo.systemUptime) }
                } catch {
                    errorDuringSave(part, error: error)
                }
            }
        }
    }

    /// Pages change cookies and their storage without end. Something new, or another sign-in, is written soon; mere
    /// changes of what is there are written once a minute. Nil: write now.
    private var websiteDataWait: Double? {
        guard let websiteDataWritten, websiteDataWritten.marks == vaultSiteData.marks else { return nil }
        let left = websiteDataWritten.at + 60 - ProcessInfo.processInfo.systemUptime
        return left > 0.5 ? left : nil
    }

    func errorDuringSave(_ part: BrowserFilePart, error: Error) {
        dirtyParts.insert(part)
        told.error = "The browser could not save its data: " + error.localizedDescription
        // Keep changes in RAM. A temporary file-protection or filesystem error
        // gets three bounded attempts, not a silent drop or a permanent write loop.
        let delays = [2.0, 8, 30], attempts = (error as? FMError) == .tooLarge ? delays.count : retryCount[part, default: 0]
        retryCount[part] = min(attempts + 1, delays.count)
        if attempts < delays.count { schedule(part, .within(delays[attempts])) }
    }

    /// Leaving the browser or the app: media stops, and what changed is saved.
    func suspend() {
        guard !vaultClosing, !tornDown else { return }
        for view in views.values { view.pauseAllMediaPlayback(completionHandler: nil) }
        root.readingList?.notePositions()
        if UIApplication.shared.applicationState == .background { root.rememberTabs(); persistNow() } else { persistSoon() }
    }

    /// Drops history older than the chosen retention (checked at most every ten minutes).
    func expireHistory() {
        guard let interval = preferences.historyRetention.interval, Date().timeIntervalSince(lastExpiry) > 600 else { return }
        lastExpiry = Date()
        if history.expire(before: Date().addingTimeInterval(-interval)) { save(.history, Self.visits) }
    }
}
