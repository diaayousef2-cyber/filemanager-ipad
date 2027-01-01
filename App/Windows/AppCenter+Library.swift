import SwiftUI
import FileManagerCore

/// Locking the private library in every window at once, and what the app does when it is left and returned to.
///
/// One window going to the background while another stays is not leaving the app: that window is covered, its
/// passcode screen goes, and nothing else happens. The decisions are `LibraryLock` and `WindowPresence` in the core,
/// where they are tested.
extension AppCenter {
    private var realms: [UUID: WindowRealm] {
        Dictionary(openWindows.map { ($0.windowID, $0.unlockPrompt ? WindowRealm.asking : .open($0.inVault)) }, uniquingKeysWith: { first, _ in first })
    }
    /// A window shows the private library.
    var libraryShown: Bool { openWindows.contains(where: \.inVault) }
    /// Something of it is on screen, the passcode screen included.
    var secret: Bool { openWindows.contains { $0.inVault || $0.unlockPrompt } }

    // MARK: Locking

    /// Everything private leaves every window before this returns; the library closes behind it once its edits are saved.
    /// - Parameter asker: gives up what it is opening too, also when nothing of the library shows yet.
    func lock(asker: AppModel? = nil) { lock(.lock, asker: asker) }
    func lock(_ reason: LibraryLock.Reason, asker: AppModel? = nil) {
        let decision = LibraryLock.decide(realms, reason)
        guard decision.library else {
            let leaving = openWindows.filter { decision.windows.contains($0.windowID) }
            leaving.forEach { $0.leaveLibrary() }
            Task { for window in leaving { await window.loadPlaylists(); await window.refresh() } }
            updateScreenGuard()
            return
        }
        // Closed windows whose jobs still run hold private state too.
        let leaving = windows.filter { decision.windows.contains($0.windowID) || $0.inVault || $0 === asker || $0.openingVaultEpoch == $0.epoch }
        let workspace = sealableWorkspace(leaving.filter { $0.inVault && !$0.windowClosed }), typed = Self.sealable(leaving.filter { !$0.windowClosed })
        // Text typed in a public file opened from here is not sealed with the library: it is kept beside that file.
        for window in leaving where window.inVault && !window.windowClosed {
            for (entry, draft) in window.typedFiles where entry.vaultID == nil { rescue(draft, of: entry, from: window) }
        }
        activeExplorerDrag = nil; draggedEntries = []
        operations.cancelAll(privateLibrary: true); operations.clear(privateLibrary: true); history.forget(privateLibrary: true)
        recentDestinations.removeAll(where: \.privateLibrary)
        if awaited?.secret == true { awaited = nil }
        let shelf = privateShelf, pendingOrders = folderOrder.pendingWrite, pendingLook = privateLookSave, closingBrowser = privateBrowser
        // The windows let go of their browsers now; their tabs are still to be saved with the leading one's.
        let browsers = closingBrowser?.family ?? []
        renewPrivateShelf()
        leaving.forEach { $0.leaveLibrary() }
        closingBrowser?.beginVaultLock()
        privateBrowser = nil; opener = nil; privateFolderTone = nil; privateBackup = nil
        if clipboard?.vault == true { clipboard = nil }
        ThumbnailLoader.shared.purge(); FolderPeeks.shared.forget(); DurationStore.shared.purge(); folderOrder.forgetPrivate(); Waveform.shared.clear()
        ShareScratch.purge(privateLibrary: true)
        // Closing the previews above stopped the players, which noted their positions.
        let positions = ResumeCenter.shared.takePrivate()
        let previous = pendingLock, rescues = rescues, downloads = downloads, vault = vault, drafts = browserDrafts
        let barrier = Task {
            await previous?.value
            // Private downloads stop and save their sealed state before the library closes.
            await downloads.closePrivate()
            if let closingBrowser {
                let result = await closingBrowser.finishVaultLock()
                withExtendedLifetime(browsers) {}
                if let owner = closingBrowser.recoveryOwner {
                    await drafts.remember(result, owner: owner, vault: vault)
                    if !result.sealed.isEmpty || !result.unsaved.isEmpty, !secret, !captured, let window = shown, !window.obscured {
                        // No private content or library name on the locked surface.
                        window.showToast("Some changes could not be saved. Keep the app open.", symbol: "exclamationmark.triangle")
                    }
                }
            }
            await rescues?.value
            await shelf.save?.value
            await shelf.groupSave?.value
            await pendingOrders?.value
            await pendingLook?.value
            await positions.pending?.value
            if let book = positions.book { try? await vault.saveResumeBook(book) }
            if let workspace, let sealed = try? await vault.sealWorkspace(workspace) {
                sealedWorkspaces.append(sealed)
            }
            if let typed, let sealed = try? await vault.sealWorkspace(typed) {
                sealedTexts.append(sealed)
                if inactiveSince != nil { keepUnsavedTexts() } else { forgetUnsavedTexts() }
            }
            await vault.lock()
        }
        pendingLock = barrier
        updateScreenGuard(); updateFaceDownLock()
        let epochs = leaving.map(\.epoch)
        Task {
            await barrier.value
            hasVault = await vault.exists
            for (window, epoch) in zip(leaving, epochs) where window.epoch == epoch && !window.windowClosed { await window.loadPlaylists(); await window.refresh() }
        }
        closePrivateWindows(leaving)
    }

    /// The opener's workspace, with the unsaved texts of the library's other windows: one library, one workspace.
    private func sealableWorkspace(_ windows: [AppModel]) -> Data? {
        // While a workspace is being restored its sealed original stays; half of it must not replace it.
        guard !windows.contains(where: \.restoringWorkspace), let first = windows.first(where: { $0 === opener }) ?? windows.first else { return nil }
        var workspace = first.workspace()
        let drafts = first.unsavedTexts(besideWorkspace: true) + windows.filter { $0 !== first }.flatMap { $0.unsavedTexts() }
        workspace.drafts = drafts.isEmpty ? nil : drafts
        return try? JSONEncoder().encode(workspace)
    }

    /// Locks at once from anywhere (three-finger swipe down, ⌘⇧L, face down).
    func panicLock() {
        guard secret else { return }
        lock()
        Haptics.thud()
    }
    /// Device lock or protected data loss: cover and lock immediately.
    func privacyLock() {
        for window in openWindows {
            window.lifecycleID = UUID()
            PrivacyShield.shared.show(window.scene); window.obscured = true
            window.stage.setCovered(true, everything: true); window.suspendBrowsers()
            window.sequence.reset()
            if !window.inVault, !window.unlockPrompt { window.stopLoading() }
        }
        if secret { lock() }
    }

    func updateScreenGuard() {
        ScreenGuard.shared.guards = { [weak self] window in
            guard let self, let scene = window.windowScene, let owner = self.windows.first(where: { $0.scene === scene }) else { return true }
            return owner.inVault || owner.unlockPrompt
        }
        ScreenGuard.shared.update(showing: secret, wanted: hideFromScreenshots)
    }
    func updateFaceDownLock() {
        if lockFaceDown && libraryShown {
            if faceDownMonitor == nil { faceDownMonitor = FaceDownMonitor { [weak self] in self?.panicLock() } }
        } else {
            faceDownMonitor?.stop(); faceDownMonitor = nil
        }
    }

    // MARK: Phases

    /// True while any of the app's screens is recorded or mirrored.
    var captured: Bool {
        UIApplication.shared.connectedScenes.contains { ($0 as? UIWindowScene)?.traitCollection.sceneCaptureState == .active }
    }

    /// The same moments told by UIKit for the whole app: inside another app's process a window's own may be missing or
    /// late. Every handler can be called twice.
    func watchApp() {
        guard !watching else { return }
        watching = true
        _ = DeviceLock.shared
        func on(_ name: Notification.Name, _ action: @escaping @MainActor (AppCenter) -> Void) {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { if let self { action(self) } } }
            systemObservers.tokens.append(token)
        }
        on(UIApplication.didBecomeActiveNotification) { center in
            // Windows that stay in the background stay covered.
            for window in center.openWindows where !window.sceneIsAway { Task { await center.active(window) } }
        }
        on(UIApplication.willResignActiveNotification) { center in center.everyWindow { center.inactive($0) } }
        on(UIApplication.didEnterBackgroundNotification) { center in center.everyWindow { center.background($0) } }
        on(UIApplication.protectedDataWillBecomeUnavailableNotification) { if $0.lockWithDevice { $0.privacyLock() } }
        on(UIApplication.userDidTakeScreenshotNotification) { center in center.openWindows.first(where: \.inVault)?.screenshotTaken() }
        on(UIScene.didDisconnectNotification) { $0.sceneLeft() }
    }

    func inactive(_ window: AppModel) {
        guard !window.windowClosed else { return }
        window.sequence.reset()
        if presence[window.windowID] != .background { presence.set(.inactive, for: window.windowID) }
        // Face ID itself makes the app inactive: covering then would flash between the passcode screen and the library.
        guard window.inVault || window.unlockPrompt, window.openingVaultEpoch != window.epoch else { return }
        PrivacyShield.shared.show(window.scene)
        window.neutralTitle()
    }

    /// May be called twice for one trip (the scene's phase and UIKit's notification).
    func background(_ window: AppModel) {
        guard !window.windowClosed else { return }
        window.lifecycleID = UUID()
        window.sequence.reset()
        presence.set(.background, for: window.windowID)
        if window.inVault || window.unlockPrompt { PrivacyShield.shared.show(window.scene); window.obscured = true; window.neutralTitle() }
        if !window.away {
            window.away = true; window.returning = true
            // Remember what was actually playing before VLC's background stop.
            if window.obscured { window.stage.setCovered(true) }
            window.stage.enteredBackground()
            window.suspendBrowsers()
            rememberWindows()
        }
        guard presence.left else { lock(.hidden(window.windowID)); return }
        leave()
    }
    /// Every window is away: the app has been left.
    private func leave() {
        guard inactiveSince == nil else { return }
        inactiveSince = MonotonicTime.now
        defer { holdForWrites() }
        keepUnsavedTexts()
        ResumeCenter.shared.flush()
        ChangePool.shared.flush()
        BackgroundKeeper.shared.left()
        downloads.enteredBackground()
        downloads.askForNotifications()
        beginBackgroundDownloads()
        if openWindows.contains(where: \.unlockPrompt) {
            // A passcode screen goes; an open library in another window keeps its own time.
            for window in openWindows where window.unlockPrompt { lock(.hidden(window.windowID)) }
        }
        watchDeviceLock()
        guard libraryShown, privacyTimeout != .never else { return }
        if privacyTimeout == .immediately { lock(); return }
        let seconds = privacyTimeout.rawValue
        privacyTimer?.cancel()
        privacyTimer = Task {
            do { try await Task.sleep(for: .seconds(seconds)); try Task.checkCancellation() }
            catch { return }
            if inactiveSince != nil { lock() }
        }
    }
    /// iPadOS says that the iPad was locked some seconds after it was. The app stays awake that long.
    private func watchDeviceLock() {
        guard lockWithDevice, libraryShown, UIApplication.shared.isProtectedDataAvailable else { return }
        var task = UIBackgroundTaskIdentifier.invalid
        func end() { if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid } }
        task = UIApplication.shared.beginBackgroundTask(withName: "Lock") { MainActor.assumeIsolated { end() } }
        Task { @MainActor [weak self] in
            for _ in 0..<15 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.inactiveSince != nil, self.libraryShown else { break }
                if DeviceLock.shared.happened() { self.privacyLock(); break }
            }
            end()
        }
    }
    /// May be called twice as well: only the newest call uncovers, and what a return needs is remembered until one does.
    func active(_ window: AppModel) async {
        guard !window.windowClosed else { return }
        let activation = UUID(); window.lifecycleID = activation
        // One closed in the app switcher while iPadOS had its scene put away tells nobody.
        if watching { closeGoneWindows() }
        guard !window.windowClosed else { return }
        window.away = false
        presence.set(.active, for: window.windowID)
        BackgroundKeeper.shared.returned()
        endBackgroundDownloads()
        privacyTimer?.cancel(); privacyTimer = nil
        if DeviceLock.shared.happened(), lockWithDevice, libraryShown { privacyLock() }
        if let start = inactiveSince, libraryShown, privacyTimeout.expired(since: start, now: MonotonicTime.now) { lock() }
        inactiveSince = nil
        closeForCapture()
        // Wait for the private tree to be cleared before uncovering an expired session.
        await pendingLock?.value
        guard window.lifecycleID == activation, inactiveSince == nil, !window.windowClosed else { return }
        guard UIApplication.shared.isProtectedDataAvailable else { if lockWithDevice { privacyLock() }; return }
        if !unsavedRead { await readUnsavedTexts() }
        guard window.lifecycleID == activation, inactiveSince == nil, !window.windowClosed else { return }
        forgetUnsavedTexts()
        window.obscured = false; window.stage.setCovered(false); PrivacyShield.shared.hide(window.scene); downloads.becameActive()
        hasVault = await vault.exists
        // Set only by a real trip to the background, never by a Control Center glance: files may have
        // changed through the Files app meanwhile.
        if window.returning {
            window.returning = false
            window.albumFilesystemRevision = UUID()
            if window.destination.explorer { await window.refresh() }
        }
    }
    func captureChanged() {
        closeForCapture()
        if UIApplication.shared.applicationState == .active { for window in openWindows where !window.sceneIsAway { Task { await active(window) } } }
    }
    /// Recording and mirroring never show the private library: it closes at once, covered while it does.
    /// Everything public can be recorded and shown on a television.
    private func closeForCapture() {
        guard captured, secret else { return }
        for window in openWindows where window.inVault || window.unlockPrompt { PrivacyShield.shared.show(window.scene); window.obscured = true }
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
