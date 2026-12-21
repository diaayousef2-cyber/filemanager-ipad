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
/// - **Screen capture** (recording, AirPlay mirroring): immediate lock.
extension AppModel {
    // MARK: Opening

    func lockoutStatus() async -> LockoutStatus { await vault.lockoutStatus() }
    var biometricKind: BiometricKind { vault.keys.biometricKind() }

    func unlock(_ passcode: String) async throws {
        let token = try await prepareAccess()
        try await vault.unlock(passcode: passcode)
        try await enterVault(token: token)
    }
    func unlockWithBiometrics() async throws {
        let token = try await prepareAccess()
        try await vault.unlockWithBiometrics(reason: "Open your private library")
        try await enterVault(token: token)
    }
    /// Creates the library and opens it.
    func createVault(passcode: String) async throws {
        let token = try await prepareAccess()
        try await vault.setup(passcode: passcode)
        hasVault = true
        try await enterVault(token: token)
    }
    /// Restores a backed-up Index folder chosen in Files and opens it.
    func restoreVault(from source: URL, passcode: String) async throws -> RestoreReport {
        let token = try await prepareAccess()
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let report = try await vault.restore(from: source, passcode: passcode)
        hasVault = true
        try await enterVault(token: token)
        return report
    }
    func replaceVault(from source: URL, passcode: String, progress: Progress) async throws {
        guard inVault, !operations.hasActive else { throw FMError.unsupported("Finish or pause current file operations first.") }
        let token = epoch
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let replacement = try await vault.prepareReplacement(from: source, passcode: passcode) { done, total in
            progress.totalUnitCount = max(1, total)
            progress.completedUnitCount = done
        }
        try Task.checkCancellation()
        guard token == epoch, inVault, !operations.hasActive else { throw FMError.locked }
        lock()
        await pendingLock?.value
        do {
            let retained = try await vault.installReplacement(replacement)
            sealedWorkspaces.removeAll()
            hasVault = true
            notice = retained == nil ? "Restore complete. Open the private library using the backup passcode." : "Restore installed. The previous encrypted library was retained at " + (retained?.lastPathComponent ?? "") + " because cleanup could not be verified."
        } catch {
            notice = "Restore stopped. The original library was kept. " + error.localizedDescription
        }
    }

    private func prepareAccess() async throws -> UUID {
        let token = epoch
        await pendingLock?.value
        guard token == epoch, !captured else { throw FMError.locked }
        return token
    }

    /// Shows the library that the store just opened (main or second, they look the same).
    func enterVault(token: UUID? = nil) async throws {
        let token = token ?? epoch
        let opened = await vault.unlocked
        guard token == epoch, opened, !captured else { await vault.lock(); throw FMError.locked }
        let state = try await vault.browserState()
        guard token == epoch, !captured else { await vault.lock(); throw FMError.locked }
        let privateBrowser = BrowserModel(vault: vault, state: state)
        privateBrowser.downloads = downloads
        privateBrowser.setGlobalMute(muteAllMedia)
        self.privateBrowser = privateBrowser
        stepPublicAside()
        hasVault = true; inVault = true; breadcrumbs = []; destination = .files; unlockPrompt = false
        searchResults = nil; searchEverywhere = false; searchTokens = []; selecting = false; forgetHistory()
        if clipboard?.vault == false { clipboard = nil }
        _ = try? await vault.purgeTrash(olderThan: Date().addingTimeInterval(-Self.trashRetention))
        let metadata = try await vault.metadataSession()
        guard token == epoch else { throw FMError.locked }
        privateAlbumSession = metadata
        folderOrder.beginPrivate(session: metadata)
        albumNavigationPath = []; await loadPlaylists()
        guard token == epoch else { throw FMError.locked }
        forgetPictureGroups()
        await ResumeCenter.shared.openPrivate(vault: vault)
        guard token == epoch else { throw FMError.locked }
        await downloads.openPrivate()
        let repair = await vault.takeRepairNotice()
        if let repair { reportRepair(repair) }
        let failed = await vault.takeFailureNotice()
        if let failed { reportFailedAttempts(failed) }
        // The workspace this library sealed; the other library's stays for when it opens.
        var found: VaultWorkspace?
        for sealed in sealedWorkspaces {
            guard let data = try? await vault.openWorkspace(sealed), let snapshot = try? JSONDecoder().decode(VaultWorkspace.self, from: data) else { continue }
            sealedWorkspaces.removeAll { $0 == sealed }; found = snapshot; break
        }
        guard token == epoch else { throw FMError.locked }
        if let snapshot = found {
            restoringWorkspace = true
            defer { restoringWorkspace = false }
            do {
                var folders: [ExplorerEntry] = []
                for id in snapshot.folders {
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
                guard token == epoch, inVault else { if let reader = resumed?.reader { await vault.release(reader) }; throw FMError.locked }
                breadcrumbs = folders; destination = snapshot.destination; search = snapshot.query
                if let resumed { presentPreview(resumed, state: snapshot.preview ?? PreviewWorkspace()) }
                if let media = snapshot.media { await stage.restore(media) { token == self.epoch && self.inVault } }
            }
        }
        guard token == epoch else { throw FMError.locked }
        await refresh()
        // Transfers the app did not finish (a crash, a kill or a lock) are offered again.
        await offerInterruptedCrossings()
        // Read a few random chunks in the background to find damage early.
        Task { [weak self] in
            guard let self else { return }
            let sample = try? await self.vault.verifySample()
            guard let damaged = sample, !damaged.isEmpty, token == self.epoch else { return }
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
            let snapshot = VaultWorkspace(folders: breadcrumbs.compactMap(\.vaultID), destination: destination, query: search, opened: opened?.entry.vaultID,
                                          preview: opened == nil ? nil : previewWorkspace, media: stage.snapshot())
            workspace = try? JSONEncoder().encode(snapshot)
        } else { workspace = nil }
        // The private windows close with the library (sealed above, they reopen with it).
        stage.closePrivate()
        epoch = UUID(); operations.cancelAll(privateLibrary: true); operations.clear(privateLibrary: true); history.forget(privateLibrary: true); dropConflicts(); recentDestinations.removeAll(where: \.privateLibrary); loadTask?.cancel(); loadTask = nil; searchTask?.cancel(); loading = false; searching = false; closePreview()
        inVault = false; searchResults = nil; entries = []; breadcrumbs = []; sequence.reset(); unlockPrompt = false
        let closingBrowser = privateBrowser
        closingBrowser?.beginVaultLock()
        privateBrowser = nil
        let pendingAlbums = playlistSave, pendingPictures = pictureGroupSave, pendingOrders = folderOrder.pendingWrite
        playlistGeneration = UUID(); privateAlbumSession = nil; albumSourceRevisions = [:]; playlists = []; playlistLoadFailed = false; loadingPlaylists = true; playlistCandidate = nil; playlistLibrary = false; albumBrowserModal = false; albumNavigationPath = []
        forgetPictureGroups()
        destination = .files; selecting = false; selection = []; sheet = nil; prompt = nil; confirmation = nil; toast = nil; highlighted = nil; settingsShown = false; trashCount = nil
        if clipboard?.vault == true { clipboard = nil }
        searchEverywhere = false; search = ""; searchTokens = []; notice = nil; forgetHistory()
        returnPublic()
        importingPhotos = false; paletteShown = false; thumbnailCandidate = nil; descriptionCandidate = nil; DocumentPickerPresenter.shared.dismiss()
        presentationID = UUID()
        ThumbnailLoader.shared.purge(); DurationStore.shared.purge(); folderOrder.forgetPrivate(); manualOrder = [:]; Task { await Waveform.shared.clear() }
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("Preview"))
        // Closing the preview above stopped the players, which noted their positions.
        let positions = ResumeCenter.shared.takePrivate()
        let previous = pendingLock
        let downloads = downloads
        let barrier = Task {
            await previous?.value
            // Private downloads stop and save their sealed state before the library closes.
            await downloads.closePrivate()
            await closingBrowser?.finishVaultLock()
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
        publicPlace = PublicPlace(breadcrumbs: breadcrumbs, destination: destination, search: search, opened: document, preview: previewWorkspace)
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
            guard let path = folder.publicPath, let url = try? publicStore.fileURL(path), FileManager.default.fileExists(atPath: url.path) else { break }
            folders.append(folder)
        }
        breadcrumbs = folders; destination = place.destination; search = place.search
        if let document = place.opened, let url = document.url, FileManager.default.fileExists(atPath: url.path) { presentPreview(document, state: place.preview) }
        stage.stepBack()
    }

    /// Locks at once from anywhere (three-finger swipe down, ⌘⇧L, face down) and shows
    /// My Files.
    func panicLock() {
        guard inVault || unlockPrompt else { return }
        lock()
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
    }
    /// Device lock, protected data loss or screen capture: cover and lock immediately.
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
        guard inVault || unlockPrompt else { return }
        PrivacyShield.shared.show()
    }
    func sceneBackground() {
        lifecycleID = UUID()
        sequence.reset()
        stage.enteredBackground()
        ResumeCenter.shared.flush()
        if inVault || unlockPrompt {
            PrivacyShield.shared.show(); obscured = true
            stage.setCovered(true)
        }
        browser.suspend(); privateBrowser?.suspend()
        downloads.enteredBackground()
        downloads.askForNotifications()
        beginBackgroundDownloads()
        guard inactiveSince == nil else { return }
        inactiveSince = ProcessInfo.processInfo.systemUptime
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
    func becomeActive() async {
        let activation = UUID(); lifecycleID = activation
        endBackgroundDownloads()
        privacyTimer?.cancel(); privacyTimer = nil
        // Set only by a real trip to the background, never by a Control Center glance.
        let wasAway = inactiveSince != nil
        if let start = inactiveSince, inVault, privacyTimeout.expired(since: start, now: ProcessInfo.processInfo.systemUptime) { lock() }
        inactiveSince = nil
        if captured { privacyLock(); return }
        // Wait for the private tree to be cleared before uncovering an expired session.
        await pendingLock?.value
        guard lifecycleID == activation, inactiveSince == nil else { return }
        guard !captured, UIApplication.shared.isProtectedDataAvailable else { privacyLock(); return }
        obscured = false; stage.setCovered(false); PrivacyShield.shared.hide(); downloads.becameActive()
        if wasAway { browser.returnedFromBackground(); privateBrowser?.returnedFromBackground() }
        hasVault = await vault.exists
        // Files may have changed through the Files app while the app was away.
        if wasAway {
            albumFilesystemRevision = UUID()
            if destination.explorer { await refresh() }
        }
    }
    func captureChanged() {
        if captured { privacyLock() }
        else if UIApplication.shared.applicationState == .active { Task { await becomeActive() } }
    }

    // MARK: Downloads while in the background

    /// Downloads keep running for the time iPadOS grants, then are checkpointed so they
    /// resume where they stopped.
    private func beginBackgroundDownloads() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Downloads") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.downloads.suspend()
                self.endBackgroundDownloads()
            }
        }
    }
    private func endBackgroundDownloads() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
