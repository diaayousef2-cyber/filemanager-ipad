import SwiftUI
import FileManagerCore

/// Opening the private library, locking it, and covering it when the app leaves the
/// screen.
///
/// Lifecycle (B-32):
/// - **Inactive** (Control Center, Notification Center, Siri, system alerts): only a cover
///   window, and only while the private library or its passcode screen is visible.
///   Playback, downloads and timers continue.
/// - **Background**: cover, pause media, flush the browser snapshot, keep downloads running
///   for as long as iPadOS allows (then checkpoint them), start the lock timer.
/// - **Screen capture** (recording, AirPlay mirroring): the private library locks at once; public screens stay visible.
extension AppModel {
    // MARK: Opening

    func lockoutStatus() async -> LockoutStatus { await vault.lockoutStatus() }
    var biometricKind: BiometricKind { vault.keys.biometricKind() }

    func unlock(_ passcode: String) async throws {
        try await withVaultAccess {
            let session = try await self.vault.unlockSession(passcode: passcode)
            return (session, Void())
        }
    }
    func unlockWithBiometrics() async throws {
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
    func restoreVault(from source: URL, passcode: String) async throws -> RestoreReport {
        try await withVaultAccess {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let opened = try await self.vault.restoreSession(from: source, passcode: passcode)
            return (opened.session, opened.report)
        }
    }
    func replaceVault(from source: URL, passcode: String, progress: Progress, session: UUID) async throws {
        guard inVault, privateAlbumSession == session else { throw FMError.locked }
        guard !operations.hasActive else { throw FMError.unsupported("Finish or pause current file operations first.") }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let replacement = try await vault.prepareReplacement(from: source, passcode: passcode, session: session) { done, total in
            progress.totalUnitCount = max(1, total)
            progress.completedUnitCount = done
        }
        try Task.checkCancellation()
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
            sealedWorkspaces.removeAll()
            browserDrafts.reset()
            hasVault = true
            notice = retained == nil ? "Restore complete. Open the private library using the backup passcode." : "Restore installed. The previous encrypted library was retained at " + (retained?.lastPathComponent ?? "") + " because cleanup could not be verified."
        } catch {
            notice = "Backup was not installed. " + error.localizedDescription
            throw error
        }
    }

    /// Only one access request drives the UI per epoch. A new request after a lock
    /// is independent of an older biometric prompt that has not returned yet.
    private func withVaultAccess<T>(_ authenticate: @MainActor () async throws -> (UUID, T)) async throws -> T {
        let token = epoch
        guard !captured else { throw FMError.unsupported("Stop recording or mirroring the screen first.") }
        guard !inVault, openingVaultEpoch != token else { throw FMError.locked }
        openingVaultEpoch = token
        defer { if openingVaultEpoch == token { openingVaultEpoch = nil } }
        await pendingLock?.value
        guard token == epoch, !captured else { throw FMError.locked }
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
            guard token == epoch, !captured else { throw FMError.locked }
            let matches = await vault.matchesSession(session)
            guard matches, token == epoch, !captured else { throw FMError.locked }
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
        var found: (sealed: Data, snapshot: VaultWorkspace)?
        for sealed in sealedWorkspaces {
            guard token == epoch, !captured else { throw FMError.locked }
            guard let data = try? await vault.openWorkspace(sealed), let snapshot = try? JSONDecoder().decode(VaultWorkspace.self, from: data) else { continue }
            found = (sealed, snapshot); break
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
        self.privateBrowser = privateBrowser
        stepPublicAside()
        activeExplorerDrag = nil; draggedEntries = []; dragRefusal = nil; dropConflicts()
        hasVault = true; inVault = true; breadcrumbs = []; destination = .files
        searchResults = nil; searchEverywhere = false; searchTokens = []; selecting = false; forgetHistory()
        if clipboard?.vault == false { clipboard = nil }
        privateAlbumSession = session
        folderOrder.beginPrivate(session: session)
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
                guard token == epoch, !captured else { throw FMError.locked }
                let visible = await vault.isVisible(id)
                let found = try? await vault.item(id)
                guard visible, let item = found, item.folder, item.parent == folders.last?.vaultID else { break }
                folders.append(Self.entry(item))
            }
            var resumed: OpenFile?
            if let id = snapshot.opened {
                let visible = await vault.isVisible(id)
                let found = try? await vault.item(id)
                if visible, let item = found, !item.folder, !MediaStage.supported(Self.entry(item)) { resumed = try? await open(Self.entry(item)) }
            }
            do { try await verify() }
            catch { if let reader = resumed?.reader { await vault.release(reader) }; throw error }
            if let album = snapshot.album { folders = FileAlbum.chain(to: album, in: playlists).map { AlbumSource.row($0, in: $0.parentID) } }
            breadcrumbs = folders; destination = snapshot.destination; search = snapshot.query
            await refresh()
            do { try await verify() }
            catch { if let reader = resumed?.reader { await vault.release(reader) }; throw error }
            unlockPrompt = false
            if let resumed {
                // Over the browser it waits, as it did when the library locked.
                if destination == .browser { parkedDocument = ParkedDocument(entry: resumed.entry, preview: snapshot.preview ?? PreviewWorkspace(), library: true); if let reader = resumed.reader { await vault.release(reader) } }
                else { presentPreview(resumed, state: snapshot.preview ?? PreviewWorkspace()) }
            }
            if let media = snapshot.media {
                await stage.restore(media) { token == self.epoch && self.inVault && !self.captured && self.privateAlbumSession == session }
            }
            try await verify()
            // A lock during asynchronous restore must leave the sealed original for
            // the next unlock, not replace it with the partially restored workspace.
            sealedWorkspaces.removeAll { $0 == found.sealed }; restoringWorkspace = false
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
        if repair.rebuilt { parts.append("The private library's file list was damaged and has been rebuilt.") }
        else if repair.droppedChanges { parts.append("Some recent changes to the private library could not be read.") }
        if repair.recoveredFiles > 0 {
            parts.append(AppModel.count(repair.recoveredFiles, "file") + (repair.recoveredFiles == 1 ? " was" : " were") + " found and put back, in their folder or in “Recovered Files”.")
        } else if repair.rebuilt || repair.droppedChanges {
            parts.append("Check your files and keep your last backup until you have verified them.")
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

    func lock() {
        let workspace: Data?
        if inVault && !restoringWorkspace {
            // A document parked behind the browser is sealed like an open one, so its draft is not lost.
            let parked = opened == nil ? parkedDocument : nil
            let snapshot = VaultWorkspace(folders: breadcrumbs.compactMap(\.vaultID), album: breadcrumbs.last?.albumID, destination: destination, query: search,
                                          opened: opened?.entry.vaultID ?? parked?.entry.vaultID,
                                          preview: opened == nil ? parked?.preview : previewWorkspace, media: stage.snapshot())
            workspace = try? JSONEncoder().encode(snapshot)
        } else { workspace = nil }
        restoringWorkspace = false
        if inVault { parkedDocument = nil }
        // The private windows close with the library (sealed above, they reopen with it).
        stage.closePrivate()
        activeExplorerDrag = nil; draggedEntries = []; dragRefusal = nil
        epoch = UUID(); operations.cancelAll(privateLibrary: true); operations.clear(privateLibrary: true); history.forget(privateLibrary: true); dropConflicts(); recentDestinations.removeAll(where: \.privateLibrary); loadTask?.cancel(); loadTask = nil; searchTask?.cancel(); loading = false; searching = false; closePreview()
        inVault = false; searchResults = nil; entries = []; breadcrumbs = []; sequence.reset(); unlockPrompt = false
        let closingBrowser = privateBrowser
        closingBrowser?.beginVaultLock()
        privateBrowser = nil
        let pendingAlbums = playlistSave, pendingPictures = pictureGroupSave, pendingOrders = folderOrder.pendingWrite
        playlistGeneration = UUID(); privateAlbumSession = nil; albumSourceRevisions = [:]; playlists = []; playlistLoadFailed = false; loadingPlaylists = true; playlistCandidate = nil; albumSheet = nil; albumMissing = nil
        forgetPictureGroups()
        destination = .files; selecting = false; selection = []; sheet = nil; prompt = nil; confirmation = nil; question = nil; textQuestion = nil; listingFailure = nil; entriesArtwork = [:]; toast = nil; highlighted = nil; settingsShown = false; trashCount = nil
        if clipboard?.vault == true { clipboard = nil }
        searchEverywhere = false; search = ""; searchTokens = []; notice = nil; forgetHistory()
        returnPublic()
        importingPhotos = false; paletteShown = false; thumbnailCandidate = nil; descriptionCandidate = nil; DocumentPickerPresenter.shared.dismiss()
        presentationID = UUID()
        ThumbnailLoader.shared.purge(); FolderPeeks.shared.forget(); StorageLook.shared.forget(); DurationStore.shared.purge(); folderOrder.forgetPrivate(); manualOrder = [:]; Waveform.shared.clear()
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("Preview"))
        // Closing the preview above stopped the players, which noted their positions.
        let positions = ResumeCenter.shared.takePrivate()
        let previous = pendingLock
        let downloads = downloads
        let closingEpoch = epoch
        let barrier = Task {
            await previous?.value
            // Private downloads stop and save their sealed state before the library closes.
            await downloads.closePrivate()
            if let closingBrowser {
                let result = await closingBrowser.finishVaultLock()
                if let owner = closingBrowser.recoveryOwner {
                    await browserDrafts.remember(result, owner: owner, vault: vault)
                    if (!result.sealed.isEmpty || !result.unsaved.isEmpty), epoch == closingEpoch, !inVault, !captured, !obscured {
                        // No private content or library name on the locked surface.
                        showToast("Some changes could not be saved. Keep the app open.", symbol: "exclamationmark.triangle")
                    }
                }
            }
            await pendingAlbums?.value
            await pendingPictures?.value
            await pendingOrders?.value
            await positions.pending?.value
            if let book = positions.book { try? await vault.saveResumeBook(book) }
            if let workspace, let sealed = try? await vault.sealWorkspace(workspace) {
                sealedWorkspaces.append(sealed)
                if sealedWorkspaces.count > 4 { sealedWorkspaces.removeFirst() }
            }
            await vault.lock()
        }
        pendingLock = barrier
        let token = epoch
        Task { await barrier.value; guard epoch == token else { return }; hasVault = await vault.exists; await loadPlaylists(); await refresh() }
    }
    /// A private library opens: My Files steps aside as it is (folder, search, open document), its
    /// media windows paused off the stage and the public browser's media paused.
    private func stepPublicAside() {
        guard publicPlace == nil, !inVault else { return }
        let document = opened.flatMap { $0.reader == nil ? $0 : nil }
        publicPlace = PublicPlace(breadcrumbs: breadcrumbs, destination: destination, search: search, opened: document, preview: previewWorkspace, parked: parkedDocument)
        parkedDocument = nil
        if document != nil { opened = nil; previewWorkspace = PreviewWorkspace() }
        stage.stepAside()
        browser.suspend()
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
        breadcrumbs = folders; destination = place.destination; search = place.search; parkedDocument = place.parked
        if let document = place.opened, let url = document.url, FileManager.default.fileExists(atPath: url.path) { presentPreview(document, state: place.preview) }
        stage.stepBack()
    }

    /// Locks at once from anywhere (three-finger swipe down, ⌘⇧L, face down) and shows
    /// My Files.
    func panicLock() {
        guard inVault || unlockPrompt else { return }
        lock()
        Haptics.thud()
    }
    /// Device lock or protected data loss: cover and lock immediately.
    func privacyLock() {
        lifecycleID = UUID()
        PrivacyShield.shared.show(); obscured = true
        stage.setCovered(true, everything: true); browser.suspend(); privateBrowser?.suspend()
        sequence.reset()
        if inVault || unlockPrompt { lock() }
        else { loadTask?.cancel(); loadTask = nil; loading = false }
    }

    // MARK: Scene phases

    /// True while any of the app's screens is recorded or mirrored.
    var captured: Bool {
        UIApplication.shared.connectedScenes.contains { ($0 as? UIWindowScene)?.traitCollection.sceneCaptureState == .active }
    }
    func sceneInactive() {
        sequence.reset()
        // Face ID itself makes the app inactive: covering then would flash between the passcode screen and the library.
        guard inVault || unlockPrompt, openingVaultEpoch != epoch else { return }
        PrivacyShield.shared.show()
    }
    /// May be called twice for one trip (the scene's phase and UIKit's notification).
    func sceneBackground() {
        lifecycleID = UUID()
        sequence.reset()
        if inVault || unlockPrompt { PrivacyShield.shared.show(); obscured = true }
        guard inactiveSince == nil else { return }
        inactiveSince = MonotonicTime.now
        returning = true
        // Remember what was actually playing before VLC's background stop.
        if obscured { stage.setCovered(true) }
        stage.enteredBackground()
        ResumeCenter.shared.flush()
        browser.suspend(); privateBrowser?.suspend()
        BackgroundKeeper.shared.left()
        downloads.enteredBackground()
        downloads.askForNotifications()
        beginBackgroundDownloads()
        if unlockPrompt { lock(); return }
        guard inVault, privacyTimeout != .never else { return }
        if privacyTimeout == .immediately { lock(); return }
        let seconds = privacyTimeout.rawValue
        privacyTimer?.cancel()
        privacyTimer = Task {
            do { try await Task.sleep(for: .seconds(seconds)); try Task.checkCancellation() }
            catch { return }
            if inactiveSince != nil { lock() }
        }
    }
    /// May be called twice as well: only the newest call uncovers, and what a return needs is remembered until one does.
    func becomeActive() async {
        let activation = UUID(); lifecycleID = activation
        BackgroundKeeper.shared.returned()
        endBackgroundDownloads()
        privacyTimer?.cancel(); privacyTimer = nil
        if let start = inactiveSince, inVault, privacyTimeout.expired(since: start, now: MonotonicTime.now) { lock() }
        inactiveSince = nil
        closeForCapture()
        // Wait for the private tree to be cleared before uncovering an expired session.
        await pendingLock?.value
        guard lifecycleID == activation, inactiveSince == nil else { return }
        guard UIApplication.shared.isProtectedDataAvailable else { privacyLock(); return }
        obscured = false; stage.setCovered(false); PrivacyShield.shared.hide(); downloads.becameActive()
        hasVault = await vault.exists
        // Set only by a real trip to the background, never by a Control Center glance: files may have
        // changed through the Files app meanwhile.
        if returning {
            returning = false
            albumFilesystemRevision = UUID()
            if destination.explorer { await refresh() }
        }
    }
    func captureChanged() {
        closeForCapture()
        if UIApplication.shared.applicationState == .active { Task { await becomeActive() } }
    }
    /// Recording and mirroring never show the private library: it closes at once, covered while it does.
    /// Everything public can be recorded and shown on a television.
    private func closeForCapture() {
        guard captured, inVault || unlockPrompt else { return }
        PrivacyShield.shared.show(); obscured = true
        lock()
    }

    // MARK: Downloads while in the background

    /// Downloads keep running for the time iPadOS grants, then are checkpointed so they
    /// resume where they stopped.
    private func beginBackgroundDownloads() {
        guard backgroundTask == .invalid, downloads.hasBackgroundWork else { return }
        let lease = UUID()
        downloadLease = lease
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Downloads") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.downloadLease == lease else { return }
                // This half minute is over, but another way keeps the app running: downloads go on.
                if BackgroundKeeper.shared.holds { self.releaseDownloadLease(); return }
                // No waiting inside UIKit's expiration callback. Normal
                // checkpoints and the early drain retain the last durable state.
                self.downloads.suspend(); self.endBackgroundDownloads()
            }
        }
        guard backgroundTask != .invalid else { downloadLease = nil; if !BackgroundKeeper.shared.holds { downloads.suspend() }; return }
        downloads.onBackgroundIdle = { [weak self] in
            guard let self, self.downloadLease == lease else { return }
            self.endBackgroundDownloads()
        }
        downloadCheckpointTimer = Task { @MainActor [weak self] in
            repeat {
                let delay = DownloadCenter.backgroundCheckpointDelay(UIApplication.shared.backgroundTimeRemaining)
                do { try await Task.sleep(for: .seconds(delay)); try Task.checkCancellation() } catch { return }
                guard let self, self.downloadLease == lease else { return }
                // While something else keeps the app running, nothing has to stop; look again later.
            } while BackgroundKeeper.shared.holds
            guard let self else { return }
            await self.downloads.checkpointForBackground()
            guard !Task.isCancelled, self.downloadLease == lease, !self.downloads.hasBackgroundWork else { return }
            self.endBackgroundDownloads()
        }
    }
    /// The keeper lost its hold while downloads were running: save where everything is within the time left.
    func backgroundHoldLost() {
        guard inactiveSince != nil, downloads.hasBackgroundWork else { return }
        releaseDownloadLease()
        beginBackgroundDownloads()
    }
    /// Gives UIKit's background task back; the downloads and the way they are kept alive stay as they are.
    private func releaseDownloadLease() {
        guard backgroundTask != .invalid else { return }
        let finished = backgroundTask; backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(finished)
    }
    private func endBackgroundDownloads() {
        downloadCheckpointTimer?.cancel(); downloadCheckpointTimer = nil; downloadLease = nil; downloads.onBackgroundIdle = nil
        guard backgroundTask != .invalid else { return }
        let finished = backgroundTask; backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(finished)
    }
}
