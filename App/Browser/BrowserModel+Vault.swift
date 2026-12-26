import SwiftUI
import WebKit
import FileManagerCore

// A browser whose state is sealed by the open private library: locking, drafts, cookies and website storage.

extension BrowserModel {
    /// Closes the browsers of every window of the library.
    func beginVaultLock() {
        for browser in family where browser !== self { browser.silence() }
        silence()
        readingList?.beginClosing()
        if privateLibrary, finalStorageCapture == nil {
            finalStorageCapture = Task { [weak self] in guard let self else { return }; await self.captureLiveStorage() }
        }
        for browser in family { browser.cancelWebTransfers() }
        stopSaving()
    }
    private func silence() {
        stage.downloadLinkDraft = nil
        vaultClosing = true
        dropSaveQuestions()
        for item in pageExports.values { item.task.cancel() }; pageExports.removeAll()
        for id in views.keys { translator.stop(id) }
        cancelImageExports(); imageHTTP?.close(); imageHTTP = nil
        for tab in Array(prompts.keys) { resolvePrompts(of: tab) }
        for view in views.values {
            // A pause can be undone by a page script while the final checkpoint
            // is running. Suspend playback and dismiss native fullscreen now.
            view.setAllMediaPlaybackSuspended(true, completionHandler: nil)
            view.closeAllMediaPresentations(completionHandler: nil)
            if view.cameraCaptureState != .none { view.setCameraCaptureState(.none, completionHandler: nil) }
            if view.microphoneCaptureState != .none { view.setMicrophoneCaptureState(.none, completionHandler: nil) }
            view.stopLoading()
        }
    }

    @discardableResult func finishVaultLock() async -> BrowserLockDrafts {
        guard privateLibrary, !tornDown, let vault, let vaultSession else { return BrowserLockDrafts() }
        if let finalStorageCapture { await finalStorageCapture.value }
        else { await captureLiveStorage() }
        finalStorageCapture = nil
        await vaultWrites?.value
        let before = vaultSiteData.cookies
        let capturedCookies = await refreshVaultCookieSnapshots(all: true)
        if !capturedCookies || before != vaultSiteData.cookies { dirtyParts.insert(.websiteData) }
        persistNow()
        await vaultWrites?.value
        await readingList?.finishClosing()
        var outcome = BrowserLockDrafts()
        if !dirtyCookies.isEmpty { outcome.unsaved.insert(.websiteData) }
        for part in dirtyParts {
            do {
                let snapshot = document(part), data = try await BackgroundWork.run { try snapshot.encoded() }
                let base: Data?, unverified: Bool
                do { base = try await vault.browserRecoveryBase(part, session: vaultSession); unverified = false }
                catch { base = nil; unverified = true }
                let draft = BrowserRecoveryDraft(part: part.rawValue, base: base, data: data,
                                                 requiresDecision: unverified || protectedParts.contains(part) || outcome.unsaved.contains(part))
                let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
                outcome.sealed[part] = try await vault.sealWorkspace(encoder.encode(draft), session: vaultSession)
            } catch { outcome.unsaved.insert(part) }
        }
        for browser in family where browser !== self { browser.tearDown() }
        tearDown()
        return outcome
    }

    /// Independent profiles/origins are sampled together. Twelve frozen views on
    /// a 16 GiB iPad now share one deadline rather than twelve successive waits.
    /// A live subframe can hold the latest login/preferences for another origin.
    func captureLiveStorage() async {
        var seen = Set<String>()
        var reads: [Task<Void, Never>] = []
        func collect(_ view: WKWebView, of browser: BrowserModel, tab: UUID, profile: UUID, origin: String, frame: WKFrameInfo?) {
            guard seen.insert(profile.uuidString + "|" + origin).inserted else { return }
            let generation = storageEpoch(profile, origin: origin)
            reads.append(Task { @MainActor [weak self = browser, weak view] in
                guard let self, let view, self.views[tab] === view,
                      let values = await self.readVaultStorage(view, frame: frame, origin: origin, generation: generation),
                      self.views[tab] === view, let index = self.tabLocation(tab)?.0, self.sessions[index].id == profile,
                      generation == self.storageEpoch(profile, origin: origin) else { return }
                self.noteVaultStorage(values, origin: origin, tab: tab)
            })
        }
        var tabSet = Set<UUID>()
        let ordered = (family.map(\.selectedTab) + Array(viewRecency.reversed())).filter { tabSet.insert($0).inserted }
            .compactMap { tab in family.first { $0.views[tab] != nil }.map { (tab, $0) } }
        // Prefer a top-level document over a possibly detached subframe.
        for (tab, browser) in ordered {
            guard let view = browser.views[tab], let (index, _) = browser.tabLocation(tab), browser.sessions[index].incognito != true,
                  let origin = view.url.flatMap(VaultBrowserWebsiteData.origin) else { continue }
            collect(view, of: browser, tab: tab, profile: browser.sessions[index].id, origin: origin, frame: nil)
        }
        for (tab, browser) in ordered {
            guard let view = browser.views[tab], let (index, _) = browser.tabLocation(tab), browser.sessions[index].incognito != true else { continue }
            for (origin, frame) in browser.storageFrames[tab] ?? [:] { collect(view, of: browser, tab: tab, profile: browser.sessions[index].id, origin: origin, frame: frame) }
        }
        for read in reads { await read.value }
    }

    /// Reads the most recent edits just before lock. A frozen content process cannot delay locking.
    func readVaultStorage(_ view: WKWebView, frame: WKFrameInfo?, origin: String, generation: UInt64) async -> [String: String]? {
        await withCheckedContinuation { continuation in
            var pending: CheckedContinuation<[String: String]?, Never>? = continuation
            view.evaluateJavaScript("globalThis.fmVaultStorage?.()", in: frame, in: VaultBrowserWebsiteData.world) { result in
                let packet = (try? result.get()) as? [String: Any]
                let actual = (packet?["origin"] as? String).flatMap(URL.init(string:)).flatMap(VaultBrowserWebsiteData.origin)
                let valid = actual == origin && packet?["generation"] as? String == String(generation)
                pending?.resume(returning: valid ? packet?["values"] as? [String: String] : nil)
                pending = nil
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(125)) {
                pending?.resume(returning: nil)
                pending = nil
            }
        }
    }

    /// Looking up a pasted file address in a brand-new private library does not require a
    /// browser process. A public persistent profile can have disk state even before its
    /// WKWebsiteDataStore is materialized; it must always take the regular snapshot path.
    func hasLoadedWebStore(for profile: UUID) -> Bool { stores[profile] != nil }

    func downloadProfileCookies(for profile: UUID) async throws -> [HTTPCookie] {
        try Task.checkCancellation()
        if let lead { return try await lead.downloadProfileCookies(for: profile) }
        guard browsingAvailable, let session = self.profile(profile) else { throw FMError.locked }
        if privateLibrary {
            guard !protectedParts.contains(.sessions), !protectedParts.contains(.websiteData) else {
                throw FMError.unsupported("The saved browser profile could not be read. Its data was kept.")
            }
            if session.incognito != true, !savedPrivateProfiles.contains(profile) { try await pinDownloadProfile(profile) }
            if !hasLoadedWebStore(for: profile), vaultSiteData.cookies[profile]?.isEmpty != false, vaultSiteData.storage[profile]?.isEmpty != false {
                return []
            }
        }
        guard let store = dataStore(for: profile) else { throw FMError.locked }
        // Restore is asynchronous too. Bound the whole preflight, not just the final WebKit
        // callback; a missing callback should neither delay locking nor start a different request.
        let values = await Self.captureCookies(store.httpCookieStore, after: cookieRestorations[profile], budget: .seconds(10))
        try Task.checkCancellation()
        guard browsingAvailable, stores[profile] === store else { throw FMError.locked }
        guard let values else { throw FMError.unsupported("The browser profile did not respond. Resume the download to try again.") }
        return values
    }

    /// A new regular private profile otherwise exists only in RAM. Its first resumable
    /// download needs the same profile UUID after lock or relaunch, not an anonymous
    /// request from a different profile. Reuse the normal sealed session snapshot.
    func pinDownloadProfile(_ profile: UUID) async throws {
        let pin: (token: UUID, ids: Set<UUID>, write: Task<Void, Never>)
        if let existing = pinningProfiles, existing.ids.contains(profile) { pin = existing }
        else {
            dirtyParts.insert(.sessions)
            write([.sessions])
            guard let pending = vaultWrites else { throw FMError.locked }
            pin = (UUID(), Set(sessions.filter { $0.incognito != true }.map(\.id)), pending)
            pinningProfiles = pin
        }
        await pin.write.value
        if pinningProfiles?.token == pin.token { pinningProfiles = nil }
        try Task.checkCancellation()
        guard browsingAvailable, sessions.contains(where: { $0.id == profile }) else { throw FMError.locked }
        guard savedPrivateProfiles.contains(profile) else {
            throw FMError.unsupported("The private download profile could not be saved. Resume the download to try again.")
        }
    }

    func dataStore(for profile: UUID) -> WKWebsiteDataStore? {
        if let store = stores[profile] { return store }
        guard !vaultClosing, !tornDown, let session = self.profile(profile) else { return nil }
        let store: WKWebsiteDataStore = privateLibrary || session.incognito == true ? .nonPersistent() : WKWebsiteDataStore(forIdentifier: profile)
        stores[profile] = store
        if privateLibrary, session.incognito != true {
            let cookies = store.httpCookieStore
            let observer = VaultCookieObserver { [weak self = root] in
                guard let self, !self.tornDown, self.stores[profile] != nil else { return }
                self.cookieRevision[profile, default: 0] &+= 1
                self.dirtyCookies.insert(profile)
                self.save(.websiteData, .pieces)
            }
            cookieObservers[profile] = observer
            let saved = vaultSiteData.cookies[profile] ?? []
            cookieRestorations[profile] = Task { [weak self = root] in
                for cookie in saved {
                    guard !Task.isCancelled else { return }
                    if let value = cookie.cookie { await cookies.setCookie(value) }
                }
                guard let self, !Task.isCancelled, self.stores[profile] === store else { return }
                cookies.add(observer)
                self.cookieRestorations[profile] = nil
            }
        }
        if !privateLibrary, session.incognito != true, !root.sessionsSaved { save(.sessions); persistSoon() }
        return store
    }

    func awaitProfileCookies(_ profile: UUID) async { await cookieRestorations[profile]?.value }

    func readyWebsiteData(_ tab: UUID) async -> Bool {
        guard let (index, _) = tabLocation(tab) else { return false }
        await awaitProfileCookies(sessions[index].id)
        return browsingAvailable && tabLocation(tab) != nil
    }

    func installVaultStorageScript(_ controller: WKUserContentController, tab: UUID) {
        let index = tabLocation(tab)?.0 ?? sessionIndex
        guard privateLibrary, sessions[index].incognito != true else { return }
        let profile = sessions[index].id
        if let script = storageScripts[profile] { controller.addUserScript(script); return }
        let values = storageSeeds[profile] ?? [:]
        let epochs = storageEpochs[profile] ?? BrowserStorageEpochs()
        // As JSON text, not as JavaScript literals: a site may keep a key named "__proto__".
        let js = VaultBrowserWebsiteData.makeScript(BundledScript.literal(values), generation: epochs.base, hosts: BundledScript.literal(epochs.hosts.mapValues { String($0) }))
        let script = WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: VaultBrowserWebsiteData.world)
        storageScripts[profile] = script
        controller.addUserScript(script)
    }

    func receiveVaultStorage(_ message: WKScriptMessage, tab: UUID) {
        guard let web = message.webView, views[tab] === web, let (index, _) = tabLocation(tab),
              let url = message.frameInfo.request.url, let origin = VaultBrowserWebsiteData.origin(url),
              let body = message.body as? [String: Any], let reported = body["origin"] as? String,
              URL(string: reported).flatMap(VaultBrowserWebsiteData.origin) == origin,
              let kind = body["kind"] as? String else { return }
        let profile = sessions[index].id
        guard body["generation"] as? String == String(storageEpoch(profile, origin: origin)) else { return }
        if !message.frameInfo.isMainFrame, ["ready", "seed", "snapshot"].contains(kind),
           storageFrames[tab]?[origin] != nil || (storageFrames[tab]?.count ?? 0) < 16 {
            storageFrames[tab, default: [:]][origin] = message.frameInfo
        }
        if kind == "seed" {
            // The document either seeded the origin or found a live value there.
            // Replace scripts in EVERY resident view using this nonpersistent
            // profile; future same-host navigations need no shield-rule change.
            if storageSeeds[profile]?.removeValue(forKey: origin) != nil {
                if storageSeeds[profile]?.isEmpty == true { storageSeeds[profile] = nil }
                replaceStorageScripts(in: profile)
            }
        } else if kind == "snapshot", let values = body["values"] as? [String: String] {
            noteVaultStorage(values, origin: origin, tab: tab)
        }
    }

    func replaceStorageScripts(in profile: UUID) {
        storageScripts[profile] = nil
        for browser in family {
            for tab in browser.sessions.first(where: { $0.id == profile })?.tabs ?? [] {
                if let view = browser.views[tab.id] { browser.installScripts(view.configuration.userContentController, tab: tab.id) }
            }
        }
    }

    func noteVaultStorage(_ values: [String: String], origin: String, tab: UUID) {
        guard privateLibrary, !tornDown, let (index, _) = tabLocation(tab), sessions[index].incognito != true else { return }
        let profile = sessions[index].id
        guard let host = URL(string: origin)?.host, !isPurging(host: host, profile: profile) else { return }
        let visited = { [history] in Set(history.entries(session: profile).compactMap { URL(string: $0.address)?.host?.lowercased() }) }
        if vaultSiteData.update(values, origin: origin, profile: profile, visited: visited) { save(.websiteData, .pieces) }
    }

    func vaultStoredHosts(_ profile: UUID) -> Set<String> {
        Set((vaultSiteData.storage[profile] ?? [:]).keys.compactMap { URL(string: $0)?.host })
    }

    func storageEpoch(_ profile: UUID, origin: String) -> UInt64 {
        storageEpochs[profile]?.epoch(host: URL(string: origin)?.host ?? "") ?? 0
    }

    func isPurging(host: String, profile: UUID) -> Bool {
        activePurges[profile]?.values.contains { $0.matches(host) } == true
    }

    // An unopened private profile has no underlying persistent WebKit store. Never materialize
    // and reseed it only to erase something; its sealed snapshot is already handled below.
    func storeToErase(_ profile: UUID) -> WKWebsiteDataStore? { privateLibrary ? stores[profile] : profileStore(profile) }

    @discardableResult
    func beginVaultPurge(_ profile: UUID, hosts: Set<String>? = nil) -> UUID? {
        guard privateLibrary else { return nil }
        let rule = BrowserStoragePurge(hosts: hosts), id = UUID()
        activePurges[profile, default: [:]][id] = rule
        storageEpochs[profile, default: BrowserStorageEpochs()].clear(rule)
        if stores[profile] != nil { cookieRevision[profile, default: 0] &+= 1 }
        vaultSiteData.cookies[profile] = vaultSiteData.cookies[profile]?.filter { !rule.matches($0.domain) }
        vaultSiteData.storage[profile] = vaultSiteData.storage[profile]?.filter { !rule.matches(URL(string: $0.key)?.host ?? "") }
        storageSeeds[profile] = storageSeeds[profile]?.filter { !rule.matches(URL(string: $0.key)?.host ?? "") }
        if vaultSiteData.storage[profile]?.isEmpty == true { vaultSiteData.storage[profile] = nil }
        vaultSiteData.storageRemoved(in: profile)
        if vaultSiteData.cookies[profile]?.isEmpty == true { vaultSiteData.cookies[profile] = nil }
        if storageSeeds[profile]?.isEmpty == true { storageSeeds[profile] = nil }
        replaceStorageScripts(in: profile)
        root.websiteDataWritten = nil
        save(.websiteData)
        return id
    }

    func finishVaultPurge(_ id: UUID?, profile: UUID) {
        guard let id, let rule = activePurges[profile]?.removeValue(forKey: id) else { return }
        if activePurges[profile]?.isEmpty == true { activePurges[profile] = nil }
        guard browsingAvailable else { return }
        if stores[profile] != nil {
            cookieRevision[profile, default: 0] &+= 1
            dirtyCookies.insert(profile)
            save(.websiteData)
        }
        // Existing scripts in unaffected origins retain their prior generation. Erased origins can
        // publish fresh post-clear edits only after WebKit finished removing the original data.
        func rearm(_ view: WKWebView, origin: String, frame: WKFrameInfo?) {
            guard let host = URL(string: origin)?.host, rule.matches(host), !isPurging(host: host, profile: profile) else { return }
            view.callAsyncJavaScript("return globalThis.fmVaultStorageRearm?.(origin, epoch)", arguments: ["origin": origin, "epoch": String(storageEpoch(profile, origin: origin))],
                                     in: frame, in: VaultBrowserWebsiteData.world, completionHandler: nil)
        }
        for browser in family {
            for tab in browser.sessions.first(where: { $0.id == profile })?.tabs ?? [] {
                guard let view = browser.views[tab.id] else { continue }
                if let origin = view.url.flatMap(VaultBrowserWebsiteData.origin) { rearm(view, origin: origin, frame: nil) }
                for (origin, frame) in browser.storageFrames[tab.id] ?? [:] { rearm(view, origin: origin, frame: frame) }
            }
        }
    }

    func dataStore(forTab id: UUID) -> WKWebsiteDataStore? {
        guard let (session, _) = tabLocation(id) else { return nil }
        return dataStore(for: sessions[session].id)
    }

    func profileStore(_ profile: UUID) -> WKWebsiteDataStore? { dataStore(for: profile) }

    /// WebKit's cookie API has no cancellation callback. Never hold the vault
    /// open indefinitely if its process is gone; nil is not an empty cookie jar.
    static func captureCookies(_ store: WKHTTPCookieStore, after restoration: Task<Void, Never>? = nil,
                                       budget: Duration) async -> [HTTPCookie]? {
        let read = CookieRead()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                read.pending = continuation
                guard !Task.isCancelled else { read.finish(nil); return }
                read.deadline = Task { @MainActor in
                    try? await Task.sleep(for: budget)
                    if !Task.isCancelled { read.finish(nil) }
                }
                let begin: @MainActor () -> Void = { [weak store, weak read] in
                    guard let read, read.pending != nil else { return }
                    guard let store else { read.finish(nil); return }
                    store.getAllCookies { [weak read] values in read?.finish(values) }
                }
                if let restoration { Task { @MainActor in await restoration.value; begin() } }
                else { begin() }
            }
        } onCancel: { Task { @MainActor in read.finish(nil) } }
    }

    @discardableResult func refreshVaultCookieSnapshots(all: Bool = false) async -> Bool {
        let originallyDirty = dirtyCookies
        let profiles = all ? Set(stores.keys) : originallyDirty
        dirtyCookies.subtract(profiles)
        var reads: [Task<Void, Never>] = []
        for id in profiles {
            guard let store = stores[id], let known = profile(id), known.incognito != true else { continue }
            // Navigation is gated on initial restore. An unfinished restore must
            // not replace a complete saved cookie jar with its partial WebKit copy.
            if cookieRestorations[id] != nil { if originallyDirty.contains(id) { dirtyCookies.insert(id) }; continue }
            let stamp = cookieRevision[id, default: 0], closing = vaultClosing
            reads.append(Task { @MainActor [weak self] in
                let cookies = await Self.captureCookies(store.httpCookieStore, budget: closing ? .milliseconds(450) : .seconds(2))
                guard let self, self.stores[id] === store else { return }
                guard let cookies, stamp == self.cookieRevision[id, default: 0] else {
                    if originallyDirty.contains(id) || stamp != self.cookieRevision[id, default: 0] { self.dirtyCookies.insert(id) }
                    return
                }
                let values = VaultBrowserWebsiteData.snapshot(cookies.filter { !self.isPurging(host: $0.domain, profile: id) }, budget: VaultBrowserWebsiteData.cookieBudget(profiles: self.sessions.count))
                self.vaultSiteData.cookies[id] = values.isEmpty ? nil : values
            })
        }
        for read in reads { await read.value }
        return originallyDirty.isDisjoint(with: dirtyCookies)
    }

    /// Ends this browser: its pages, timers and transfers, and for a private library everything it knew.
    func tearDown() {
        guard !tornDown else { return }
        tornDown = true
        dropSaveQuestions()
        stage.downloadLinkDraft = nil
        cancelImageExports(); imageHTTP?.close(); imageHTTP = nil
        stopSaving()
        foregroundReturn = nil; memoryWarning = nil
        if lead != nil { endFollowing(); return }
        // Pictures of private pages do not outlive the open library.
        HistoryPictures.removeAll()
        snapshots.removeAll()
        icons.removeAll()
        readingList?.close(); readingList = nil; pendingChoice = nil; filtersDraft = nil
        if privateLibrary { shield.closePrivateRules() }
        for id in Array(views.keys) { unloadView(id) }
        cancelWebTransfers()
        for (id, store) in stores { if let observer = cookieObservers[id] { store.httpCookieStore.remove(observer) } }
        cookieObservers = [:]
        for restoration in cookieRestorations.values { restoration.cancel() }
        cookieRestorations = [:]
        stores = [:]
        for page in pages.values { page.media = nil }
        prompts = [:]
        recentlyClosed = [:]
        forwardTabs = [:]
        closedBatch = nil
        landing = nil
        if privateLibrary {
            // An outstanding platform completion must not keep an entire closed
            // profile (passwords, website storage, pages or pictures) alive.
            pages = [:]
            credentials = [:]; trustExceptions = [:]; visitGrants = [:]
            storageSeeds = [:]; storageScripts = [:]; storageEpochs = [:]; activePurges = [:]; storageFrames = [:]; vaultSiteData = VaultBrowserWebsiteData()
            shieldTabs = [:]; incognitoScopes = [:]; incognitoSites = [:]; siteSettings = [:]; incognitoLearned = [:]; antiAdblockTrial = [:]; antiAdblockTried = [:]
            interactionStates = [:]; cookieRevision = [:]; dirtyCookies = []; savedPrivateProfiles = []; pinningProfiles = nil
            bookmarks = BookmarkTree(); history = BrowsingHistory(); preferences = BrowserPreferences()
            sessions = [BrowserSession(name: "Everyday")]; selectedSession = sessions[0].id
        }
    }

    func cancelWebTransfers() {
        let transfers = Array(webTransfers.values)
        webTransfers.removeAll()
        for transfer in transfers {
            transfer.download.cancel(nil)
            transfer.meter?.cancel()
            if privateLibrary, let staging = transfer.staging { try? FileManager.default.removeItem(at: staging) }
            else if let id = transfer.item { downloads?.failExternal(id, error: CancellationError()) }
        }
    }
}

@MainActor private final class CookieRead {
    var pending: CheckedContinuation<[HTTPCookie]?, Never>?
    var deadline: Task<Void, Never>?
    func finish(_ cookies: [HTTPCookie]?) {
        guard let pending else { return }
        self.pending = nil; deadline?.cancel(); deadline = nil
        pending.resume(returning: cookies)
    }
}
