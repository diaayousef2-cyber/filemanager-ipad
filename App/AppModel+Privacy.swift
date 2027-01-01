import SwiftUI
import FileManagerCore

/// Opening the private library, locking it, and covering it when the app leaves the
/// screen.
///
/// Locking, and the app's phases for all its windows: `AppCenter+Library.swift`.
///
/// Lifecycle (B-32):
/// - **Inactive** (Control Center, Notification Center, Siri, system alerts): only a cover
///   window, and only while the private library or its passcode screen is visible.
///   Playback, downloads and timers continue.
/// - **Background**: cover, pause media, flush the browser snapshot, keep downloads running
///   for as long as iPadOS allows (then checkpoint them), start the lock timer.
/// - **Screen capture** (recording, AirPlay mirroring): the private library locks at once; public screens stay visible.
extension RestoreReport {
    /// Which small lists are not there after the restore; nil when none is missing.
    var missingLists: String? {
        let names = lists + secondLists.filter { !lists.contains($0) }
        return names.isEmpty ? nil : "Damaged in the backup and therefore not restored: " + names.joined(separator: ", ") + ". These start empty; the backup itself was not changed."
    }
}

extension AppModel {
    // MARK: Opening

    func lockoutStatus() async -> LockoutStatus { await vault.lockoutStatus() }
    var biometricKind: BiometricKind { vault.keys.biometricKind() }

    /// The hidden way was taken: the library that is open in another window shows here too; else its passcode is asked.
    func askForLibrary() { if !enterOpenLibrary() { unlockPrompt = true } }

    func unlock(_ passcode: String) async throws {
        if enterOpenLibrary() { return }
        try await withVaultAccess {
            let session = try await self.vault.unlockSession(passcode: passcode)
            return (session, Void())
        }
    }
    func unlockWithBiometrics() async throws {
        if enterOpenLibrary() { return }
        try await withVaultAccess {
            let session = try await self.vault.unlockBiometricSession(reason: "Open your private library")
            return (session, Void())
        }
    }
    /// Creates the library and opens it.
    func createVault(passcode: String) async throws {
        try await withVaultAccess {
            let session = try await self.vault.setupSession(passcode: passcode)
            return (session, Void())
        }
    }
    /// Restores a backed-up Index folder chosen in Files and opens it.
    func restoreVault(from source: URL, passcode: String, progress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> RestoreReport {
        try await withVaultAccess {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let opened = try await self.vault.restoreSession(from: source, passcode: passcode, progress: progress)
            return (opened.session, opened.report)
        }
    }
    /// Copies and checks a backup that is to replace the library. Nothing is switched yet: small lists that are damaged
    /// in it are in the report, and the owner is asked first. Letting go of the result removes the copy.
    func prepareRestore(from source: URL, passcode: String, progress: Progress, session: UUID) async throws -> VaultStore.Replacement {
        guard inVault, privateAlbumSession == session else { throw FMError.locked }
        guard !operations.hasActive else { throw FMError.unsupported("Finish or pause current file operations first.") }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let replacement = try await vault.prepareReplacement(from: source, passcode: passcode, session: session) { done, total in
            progress.totalUnitCount = max(1, total)
            progress.completedUnitCount = done
        }
        try Task.checkCancellation()
        return replacement
    }
    func replaceVault(with replacement: VaultStore.Replacement, session: UUID) async throws {
        guard inVault, privateAlbumSession == session, !operations.hasActive else { throw FMError.locked }
        lock()
        await pendingLock?.value
        try await installPreparedBackup(replacement)
    }

    /// Only the atomic exchange commits a restore. Keep the global notice (the
    /// lock dismisses Settings) and propagate a failed installation to the caller.
    func installPreparedBackup(_ replacement: VaultStore.Replacement) async throws {
        do {
            let retained = try await vault.installReplacement(replacement)
            sealedWorkspaces.removeAll(); center.sealedTexts.removeAll(); center.forgetUnsavedTexts()
            browserDrafts.reset()
            hasVault = true
            let text = retained == nil ? "Restore complete. Open the private library using the backup passcode." : "Restore installed. The previous encrypted library was retained at " + (retained?.lastPathComponent ?? "") + " because cleanup could not be verified."
            notice = [text, replacement.report.missingLists].compactMap { $0 }.joined(separator: "\n\n")
        } catch {
            notice = "Backup was not installed. " + error.localizedDescription
            throw error
        }
    }

    /// What a fresh installation is told about a restore that was not complete.
    static func restoreNotice(_ report: RestoreReport) -> String? {
        var parts: [String] = []
        if !report.missing.isEmpty {
            parts.append(count(report.missing.count, "file") + " could not be read in the backup and were left out: " + report.missing.prefix(5).joined(separator: ", ") + (report.missing.count > 5 ? ", …" : "") + ".")
        }
        if let lists = report.missingLists { parts.append(lists) }
        if parts.isEmpty, report.incomplete { parts.append("Some data could not be verified or had to be recovered. Keep the original backup and check Recovered Files.") }
        return parts.isEmpty ? nil : "The backup was restored. " + parts.joined(separator: " ")
    }

    /// Only one access request drives the UI per epoch. A new request after a lock
    /// is independent of an older biometric prompt that has not returned yet.
    private func withVaultAccess<T>(_ authenticate: @MainActor () async throws -> (UUID, T)) async throws -> T {
        let token = epoch
        guard !captured else { throw FMError.unsupported("Stop recording or mirroring the screen first.") }
        guard !center.libraryShown, openingVaultEpoch != token, !libraryOpensElsewhere else { throw FMError.locked }
        openingVaultEpoch = token
        defer {
            if openingVaultEpoch == token { openingVaultEpoch = nil }
            // One passcode is enough: the windows that were asking for it show the library as well.
            for window in center.openWindows where window.unlockPrompt { window.enterOpenLibrary() }
        }
        await pendingLock?.value
        guard token == epoch, !windowClosed, !captured else { throw FMError.locked }
        let (session, value) = try await authenticate()
        try await enterVault(token: token, session: session)
        return value
    }

    /// An obsolete completion may retire only the store session it actually opened.
    /// Never interrupt the real lock barrier while it flushes that session's edits.
    func enterVault(token: UUID, session: UUID) async throws {
        do { try await finishOpeningVault(token: token, session: session) }
        catch {
            // Half open (its browser, lists or notices could not be read): back out completely. Private
            // screens over a closed library would show nothing and lose whatever is done in them.
            if token == epoch, inVault, privateAlbumSession == session {
                lock()
                notice = "The library could not be opened. " + error.localizedDescription
            }
            if token != epoch { await pendingLock?.value }
            await vault.lock(ifSession: session)
            throw error
        }
    }

    private func finishOpeningVault(token: UUID, session: UUID) async throws {
        func verify() async throws {
            guard token == epoch, !windowClosed, !captured else { throw FMError.locked }
            let matches = await vault.matchesSession(session)
            guard matches, token == epoch, !windowClosed, !captured else { throw FMError.locked }
        }
        try await verify()
        var state = try await vault.browserState()
        let context = try await vault.browserRecoveryContext()
        try await verify()
        let previousBrowserDrafts = browserDrafts.items[context.vaultID]?.count ?? 0
        if previousBrowserDrafts > 0 {
            state = await browserDrafts.recover(owner: context.vaultID, vault: vault, state: state,
                                                active: { self.epoch == token && !self.captured })
            try await verify()
        }
        // Identify the matching sealed snapshot before exposing this realm. A lock
        // during setup must not seal a half-restored workspace in its place.
        var found: (sealed: Data, snapshot: VaultWorkspace)?, texts: [VaultWorkspace.Draft] = [], opened: [Data] = []
        // A durable text-only record can accompany a richer in-memory snapshot. Read each
        // actual record once; a decryptable but undecodable record is not acknowledged.
        let workspaceSet = Set(sealedWorkspaces)
        let candidates = sealedWorkspaces + center.sealedTexts.filter { !workspaceSet.contains($0) }
        for sealed in candidates {
            guard token == epoch, !windowClosed, !captured else { throw FMError.locked }
            guard let data = try? await vault.openWorkspace(sealed), let snapshot = try? JSONDecoder().decode(VaultWorkspace.self, from: data) else { continue }
            opened.append(sealed); texts += snapshot.drafts ?? []
            // Normally there is one. Of several, the newest is shown and what was typed in the others is kept.
            if found == nil || snapshot.textsOnly != true {
                if let old = found?.snapshot {
                    if let note = old.preview?.note, let id = old.opened { texts.append(.init(item: id, name: "Text.txt", text: note)) }
                    texts += Self.typed(old.media?.documents ?? [])
                }
                found = (sealed, snapshot)
            }
        }
        try await verify()
        if found != nil { restoringWorkspace = true }
        defer { if epoch == token, privateAlbumSession == session { restoringWorkspace = false } }
        let privateBrowser = BrowserModel(vault: vault, state: state, unreadable: context.unreadable, session: session)
        privateBrowser.recoveryMemory = browserDrafts
        privateBrowser.recoveryOwner = context.vaultID
        if browserDrafts.items[context.vaultID] != nil || browserDrafts.failed.contains(context.vaultID) {
            privateBrowser.error = "Some browser changes could not be safely restored. Open Browser Settings → Unsaved Browser Changes before closing the app."
        }
        privateBrowser.downloads = downloads
        privateBrowser.setGlobalMute(muteAllMedia)
        privateBrowser.windowID = windowID
        self.privateBrowser = privateBrowser; center.privateBrowser = privateBrowser; center.opener = self
        connectBrowser(privateBrowser)
        stepPublicAside()
        activeExplorerDrag = nil; draggedEntries = []; dropConflicts()
        hasVault = true; inVault = true; breadcrumbs = []; destination = .files
        searchResults = nil; searchEverywhere = false; searchTokens = []; selecting = false; forgetHistory()
        // What was copied in My Files stays for the windows that still show it.
        if clipboard?.vault == false, center.openWindows.count == 1 { clipboard = nil }
        privateAlbumSession = session
        folderOrder.beginPrivate(session: session)
        let look = try? await vault.look(session: session)
        try await verify()
        center.privateFolderTone = look?.folderTone.flatMap(FolderTone.init(rawValue:)); center.privateBackup = look?.backup
        _ = try? await vault.purgeTrashOnOpen(olderThan: Date().addingTimeInterval(-Self.trashRetention), session: session)
        try await verify()
        // The passcode screen gives way once there is something to see; everything else follows.
        if found == nil { await refresh(); try await verify(); unlockPrompt = false }
        await loadPlaylists()
        try await verify()
        forgetPictureGroups()
        await ResumeCenter.shared.openPrivate(vault: vault, session: session)
        try await verify()
        await downloads.openPrivate()
        try await verify()
        let notices = try await vault.openingNotices(session: session)
        try await verify()
        if let repair = notices.repair { reportRepair(repair) }
        if let failed = notices.failures { reportFailedAttempts(failed) }
        if previousBrowserDrafts > 0 || browserDrafts.failed.contains(context.vaultID) {
            let message = browserDrafts.items[context.vaultID] != nil || browserDrafts.failed.contains(context.vaultID)
                ? "Some browser changes were not saved. Review Unsaved Browser Changes in Browser Settings before quitting."
                : "Browser changes that could not be saved before locking have been recovered."
            notice = notice.map { $0 + "\n\n" + message } ?? message
        }
        // The workspace this library sealed; the other library's stays for when it opens.
        if let found {
            let snapshot = found.snapshot
            var folders: [ExplorerEntry] = []
            for id in snapshot.folders {
                guard token == epoch, !windowClosed, !captured else { throw FMError.locked }
                let visible = await vault.isVisible(id)
                let found = try? await vault.item(id)
                guard visible, let item = found, item.folder, item.parent == folders.last?.vaultID else { break }
                folders.append(Self.entry(item))
            }
            var resumed: OpenFile?
            if let id = snapshot.opened {
                let visible = await vault.isVisible(id)
                let found = try? await vault.item(id)
                let kind = snapshot.openedAs.flatMap(FileKind.init(rawValue:))
                if visible, let item = found, !item.folder, !(kind ?? item.kind).media { resumed = try? await open(Self.entry(item), as: kind) }
            }
            // Its document cannot be shown again (deleted in another window, damaged): the text becomes a file.
            if resumed == nil, let id = snapshot.opened, let note = snapshot.preview?.note {
                texts.append(.init(item: id, name: (try? await vault.item(id))?.name ?? "Text.txt", text: note))
            }
            do { try await verify() }
            catch { if let reader = resumed?.reader { await vault.release(reader) }; throw error }
            if let album = snapshot.album { folders = FileAlbum.chain(to: album, in: playlists).map { AlbumSource.row($0, in: $0.parentID) } }
            breadcrumbs = folders; destination = placeBeside(snapshot.destination, behind: nil); search = snapshot.query
            await refresh()
            do { try await verify() }
            catch { if let reader = resumed?.reader { await vault.release(reader) }; throw error }
            unlockPrompt = false
            if let resumed {
                // Over the browser it waits, as it did when the library locked.
                if destination == .browser { parkedDocument = ParkedDocument(entry: resumed.entry, preview: snapshot.preview ?? PreviewWorkspace(), library: true, openedAs: resumed.openedAs); if let reader = resumed.reader { await vault.release(reader) } }
                else { presentPreview(resumed, state: snapshot.preview ?? PreviewWorkspace()) }
            }
            // What was typed and is back in its editor.
            var shownAgain: [VaultWorkspace.Draft] = []
            if resumed != nil, let id = snapshot.opened, let note = snapshot.preview?.note { shownAgain.append(.init(item: id, name: "", text: note)) }
            if let media = snapshot.media {
                func current() -> Bool { token == self.epoch && self.inVault && !self.captured && self.privateAlbumSession == session }
                // Like the full-screen one: where a document cannot be shown again, what was typed in it becomes a file.
                let lost = await stage.restoreDocuments(media, isCurrent: current), ids = Set(lost.map(\.id))
                texts += Self.typed(lost)
                shownAgain += Self.typed((media.documents ?? []).filter { !ids.contains($0.id) })
                await stage.restore(media, isCurrent: current)
            }
            try await verify()
            // A lock during asynchronous restore must leave the sealed original for
            // the next unlock, not replace it with the partially restored workspace.
            // Do not also publish it as a recovered file.
            texts.removeAll { text in shownAgain.contains { $0.item == text.item && $0.text.utf8.elementsEqual(text.text.utf8) } }
            let failed = await rescueTexts(texts, session: session)
            try await verify()
            // First seal any text that could not be published. On failure the exact old
            // ciphertext remains recoverable; never clear an original merely because it opens.
            var retry: Data?
            if !failed.isEmpty {
                let waiting = VaultWorkspace(folders: [], destination: .files, query: "", drafts: failed, textsOnly: true)
                if let data = try? JSONEncoder().encode(waiting) { retry = try? await vault.sealWorkspace(data, session: session) }
                try await verify()
            }
            if failed.isEmpty || retry != nil {
                let consumed = Set(opened)
                sealedWorkspaces.removeAll { consumed.contains($0) }
                center.sealedTexts.removeAll { consumed.contains($0) }
                if let retry { sealedWorkspaces.append(retry); center.sealedTexts.append(retry) }
                center.forgetUnsavedTexts()
            }
            restoringWorkspace = false
        }
        try await verify()
        unlockPrompt = false
        // Transfers the app did not finish (a crash, a kill or a lock) are offered again.
        await offerInterruptedCrossings()
        try await verify()
        // Read a few random chunks in the background to find damage early.
        Task { [weak self] in
            guard let self, token == self.epoch, self.privateAlbumSession == session else { return }
            let sample = try? await self.vault.verifySample(session: session)
            guard let damaged = sample, !damaged.isEmpty, token == self.epoch, self.privateAlbumSession == session else { return }
            self.notice = "These files in the private library are damaged and cannot be read: " + damaged.prefix(5).joined(separator: ", ") + (damaged.count > 5 ? ", …" : "") + ". Restore them from a backup."
        }
    }

    /// Says what an unlock repaired. Nothing is ever deleted by a repair.
    private func reportRepair(_ repair: VaultRepair) {
        var parts: [String] = []
        if repair.rebuilt { parts.append("The private library’s file list was damaged and has been rebuilt.") }
        else if repair.droppedChanges { parts.append("Some recent changes to the private library could not be read.") }
        if repair.recoveredFiles > 0 {
            parts.append(AppModel.count(repair.recoveredFiles, "file") + (repair.recoveredFiles == 1 ? " was" : " were") + " found and put back, in their folder or in “Recovered Files”.")
        } else if repair.rebuilt || repair.droppedChanges {
            parts.append("Check your files and keep your last backup until you have verified them.")
        }
        if repair.conflictingCopies > 0 {
            parts.append("Both copies were kept for " + AppModel.count(repair.conflictingCopies, "file") + ". A normal backup cannot keep both. Lock the library and choose Copy Encrypted Library, or copy the entire encrypted library folder in Files.")
        }
        if repair.rebuilt || repair.droppedChanges { parts.append("A copy of the damaged records was kept for the recovery tool.") }
        notice = parts.joined(separator: " ")
    }
    /// Someone else trying passcodes while the iPad was away gets an alert; a typo just
    /// before a successful entry does not.
    private func reportFailedAttempts(_ failed: UnlockAttempts) {
        let age = failed.lastFailure.map { Date().timeIntervalSince1970 - $0 } ?? .infinity
        let count = failed.failures == 1 ? "1 incorrect passcode was" : "\(failed.failures) incorrect passcodes were"
        if age > 120 {
            var text = count + " entered since the library was last opened"
            if let last = failed.lastFailure { text += ", most recently " + Date(timeIntervalSince1970: last).formatted(date: .abbreviated, time: .shortened) }
            text += "."
            notice = notice.map { $0 + "\n\n" + text } ?? text
        } else if failed.failures >= 3 {
            showToast(count + " entered before this one.", symbol: "exclamationmark.shield")
        }
    }

    // MARK: Locking

    /// Closes the library, in every window that shows it.
    func lock() { center.lock(asker: self) }

    /// Everything private leaves this window. The library itself, and what windows share, is closed by `AppCenter`.
    func leaveLibrary() {
        restoringWorkspace = false
        // The private windows close with the library (sealed before, they reopen with it). Under a passcode screen that goes
        // the stage still holds My Files' own, perhaps with something typed in them: they stay.
        if inVault { parkedDocument = nil; stage.closePrivate() }
        epoch = UUID(); dropConflicts(); loadTask?.cancel(); loadTask = nil; searchTask?.cancel(); loading = false; searching = false; openedFrom = nil
        inVault = false; searchResults = nil; entries = []; breadcrumbs = []; sequence.reset(); unlockPrompt = false
        privateBrowser = nil
        privateAlbumSession = nil; playlistCandidate = nil; albumSheet = nil; albumMissing = nil
        pictureGroupOpenGeneration = UUID(); pictureGroupsShown = false
        destination = .files; selecting = false; selection = []; sheet = nil; prompt = nil; confirmation = nil; question = nil; textQuestion = nil; listingFailure = nil; entriesArtwork = [:]; toast = nil; highlighted = nil; settingsShown = false; trashCount = nil; operationsShown = false
        searchEverywhere = false; search = ""; searchTokens = []; notice = nil; forgetHistory()
        returnPublic()
        importingPhotos = false; paletteShown = false; thumbnailCandidate = nil; descriptionCandidate = nil; documentPicker.dismiss()
        presentationID = UUID(); manualOrder = [:]; promptText = ""
        neutralTitle()
        saveArrivals(privately: false)
    }

    /// What this window shows of the library, to seal with it.
    func workspace() -> VaultWorkspace {
        TextDraft.settleAll()
        // A document parked behind the browser is sealed like an open one, so its draft is not lost.
        let parked = opened == nil ? parkedDocument : nil
        return VaultWorkspace(folders: breadcrumbs.compactMap(\.vaultID), album: breadcrumbs.last?.albumID, destination: destination, query: search,
                              opened: opened?.entry.vaultID ?? parked?.entry.vaultID, openedAs: (opened == nil ? parked?.openedAs : opened?.openedAs)?.rawValue,
                              preview: opened == nil ? parked?.preview : previewWorkspace, media: stage.snapshot())
    }
    /// The private texts typed in this window and not saved. - Parameter besideWorkspace: without the one `workspace` holds.
    func unsavedTexts(besideWorkspace: Bool = false) -> [VaultWorkspace.Draft] {
        // It holds the open document, else the parked one.
        let parked = parkedDocument.flatMap { document in document.preview.note == nil ? nil : (document.entry, document.preview) }
        let texts = !besideWorkspace ? typedFiles : opened == nil ? [] : parked.map { [$0] } ?? []
        return texts.compactMap { entry, preview in
            guard let id = entry.vaultID, let note = preview.note else { return nil }
            return VaultWorkspace.Draft(item: id, name: entry.name, text: note)
        }
    }
    private static func typed(_ documents: [StageDocumentSnapshot]) -> [VaultWorkspace.Draft] {
        documents.compactMap { document in document.preview.note.map { .init(item: document.source, name: "Text.txt", text: $0) } }
    }
    /// Texts of the other windows that were open when the library locked: each becomes a file beside its original.
    private func rescueTexts(_ drafts: [VaultWorkspace.Draft], session: UUID) async -> [VaultWorkspace.Draft] {
        guard !drafts.isEmpty else { return [] }
        struct Key: Hashable {
            let item: UUID; let text: String
            static func == (a: Self, b: Self) -> Bool { a.item == b.item && a.text.utf8.elementsEqual(b.text.utf8) }
            func hash(into hasher: inout Hasher) { hasher.combine(item); hasher.combine(text) }
        }
        var kept: [String] = [], failed: [VaultWorkspace.Draft] = [], seen = Set<Key>()
        for draft in drafts where seen.insert(Key(item: draft.item, text: draft.text)).inserted {
            let name = "Recovered " + draft.name, parent = (try? await vault.item(draft.item))?.parent
            let bytes = Data(draft.text.utf8)
            do { try await vault.importData(bytes, name: name, parent: parent, uniquing: true, session: session) }
            catch {
                if parent == nil { failed.append(draft); continue }
                do { try await vault.importData(bytes, name: name, parent: nil, uniquing: true, session: session) }
                catch { failed.append(draft); continue }
            }
            kept.append("“" + name + "”")
        }
        guard privateAlbumSession == session else { return failed }
        var messages: [String] = []
        if !kept.isEmpty { messages.append("Text that was not saved when the library locked was kept as " + kept.joined(separator: ", ") + ".") }
        if !failed.isEmpty { messages.append("Some text could not be saved. It will be tried again when this library opens.") }
        if !messages.isEmpty {
            notice = ([notice].compactMap { $0 } + messages).joined(separator: "\n\n")
        }
        if !kept.isEmpty { await refresh() }
        return failed
    }
    /// A private library opens: My Files steps aside as it is (folder, search), its open documents and
    /// media windows paused off the stage and the public browser's media paused.
    func stepPublicAside() {
        guard publicPlace == nil, !inVault else { return }
        TextDraft.settleAll()
        publicPlace = PublicPlace(breadcrumbs: breadcrumbs, destination: destination, search: search,
                                  searchEverywhere: searchEverywhere, searchTokens: searchTokens, behindBrowser: behindBrowser,
                                  parked: parkedDocument)
        parkedDocument = nil
        stage.stepAside()
        ownBrowser?.suspend()
    }

    /// Back in My Files after locking: it is as it was left (folders that went away meanwhile
    /// are skipped), and its media windows come back.
    private func returnPublic() {
        guard let place = publicPlace else { return }
        publicPlace = nil
        var folders: [ExplorerEntry] = []
        for folder in place.breadcrumbs {
            if folder.albumID != nil { folders.append(folder); continue }
            guard let path = folder.publicPath, let url = try? publicStore.fileURL(path), FileManager.default.fileExists(atPath: url.path) else { break }
            folders.append(folder)
        }
        breadcrumbs = folders; destination = placeBeside(place.destination, behind: place.behindBrowser); search = place.search; parkedDocument = place.parked
        behindBrowser = place.behindBrowser; searchTokens = place.searchTokens; searchEverywhere = place.searchEverywhere
        for (id, document) in stage.away?.documents ?? [:] {
            if let url = document.file.url, FileManager.default.fileExists(atPath: url.path),
               document.file.entry.publicIdentity.map({ PublicFileIdentity.read(url) == $0 }) ?? true { continue }
            // Moved or deleted meanwhile, from inside the library.
            stage.dropAway(id)
        }
        stage.stepBack()
        returnToDocument()
    }

    func panicLock() { center.panicLock() }
    func privacyLock() { center.privacyLock() }
    /// This window's phases. May be called twice for one trip (the scene's phase and UIKit's notification).
    func sceneInactive() { center.inactive(self) }
    func sceneBackground() { center.background(self) }
    func becomeActive() async { await center.active(self) }
    func stopLoading() { loadTask?.cancel(); loadTask = nil; loading = false }
}
