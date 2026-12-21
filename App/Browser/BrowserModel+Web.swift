import Photos
import ImageIO
import UniformTypeIdentifiers
import SwiftUI
import WebKit
import FileManagerCore

// The web platform around pages (A09): JavaScript dialogs, sign-in and certificate questions, camera,
// microphone and motion permissions, links to other apps, load failures, link and image actions,
// bookmarks and history, and clearing browsing data. Everything here is memory only, except website
// permissions the person chooses to remember (saved with the website settings).

/// A full error page in place of a tab's content.
struct BrowserPageError: Equatable {
    var kind: BrowserFailureKind?
    var url: URL?
    var detail: String
    /// The content process ended more than once in a short time.
    var crashed = false
    /// The certificate can be trusted for this app session.
    var canVisitAnyway = false

    var title: String {
        if crashed { return "This page keeps closing" }
        switch kind {
        case .offline: return "You’re offline"
        case .hostNotFound: return "Server not found"
        case .cannotConnect: return "Can’t connect to the server"
        case .timedOut: return "The server didn’t respond"
        case .connectionLost: return "The connection was lost"
        case .tooManyRedirects: return "Too many redirects"
        case .badServerResponse: return "The server sent a bad response"
        case .insecure: return "This connection isn’t private"
        case .clientCertificate: return "This site needs a certificate"
        case .badAddress: return "This address can’t be opened"
        case .other, nil: return "Page unavailable"
        }
    }

    var symbol: String {
        if crashed { return "exclamationmark.triangle" }
        switch kind {
        case .offline: return "wifi.slash"
        case .insecure, .clientCertificate: return "lock.trianglebadge.exclamationmark"
        case .hostNotFound, .cannotConnect, .timedOut, .connectionLost: return "network.slash"
        default: return "exclamationmark.triangle"
        }
    }

    var advice: String {
        if crashed { return "iPadOS closed this page because it used too much memory or stopped responding. Reload to try again." }
        switch kind {
        case .offline: return "Check Wi-Fi or cellular data, then reload."
        case .hostNotFound: return "Check the address for typos. The site may also be down."
        case .cannotConnect, .timedOut, .connectionLost: return "The site may be busy or down. Try again in a moment."
        case .tooManyRedirects: return "The site keeps sending the browser elsewhere. Clearing this site’s data can help."
        case .insecure(let bypassable): return bypassable
            ? "The site’s certificate isn’t valid. Someone may be pretending to be this site to steal your information."
            : "A secure connection to this site couldn’t be made."
        case .clientCertificate: return "This site asks for a personal certificate, which this browser doesn’t support."
        default: return "Try again, or check the address."
        }
    }
}

/// A short message over a page that stays visible.
struct BrowserBanner: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var symbol: String
    var url: URL?
    /// Typed text that can be searched instead.
    var search: String?
    var retry = false
}

enum BrowserPermissionKind: String, CaseIterable, Identifiable {
    case camera, microphone, motion
    var id: Self { self }
    var title: String {
        switch self {
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .motion: "Motion and Orientation"
        }
    }
    var symbol: String {
        switch self {
        case .camera: "camera"
        case .microphone: "mic"
        case .motion: "gyroscope"
        }
    }
    var setting: WritableKeyPath<BrowserSiteSettings, SitePermission?> {
        switch self {
        case .camera: \.camera
        case .microphone: \.microphone
        case .motion: \.motion
        }
    }
}

enum BrowserPermissionChoice { case allow, allowWhileVisiting, deny }

struct BrowserPromptAnswer {
    var accepted = false
    var text: String?
    var user = ""
    var password = ""
    var permission = BrowserPermissionChoice.deny
    var blockDialogs = false
    static let dismissed = BrowserPromptAnswer()
}

/// One question a page (or a link) asks. Its handler runs exactly once: when answered, or with the
/// dismissed answer when the tab closes, unloads or navigates away.
@MainActor final class BrowserPrompt: Identifiable {
    enum Kind {
        case alert(String)
        case confirm(String)
        case text(String, defaultText: String)
        case credentials(realm: String?, failed: Bool, secure: Bool)
        case permission([BrowserPermissionKind])
        case openApp(URL, ExternalApp)
    }
    let id = UUID()
    let tab: UUID
    let kind: Kind
    /// The host asking, as people should read it.
    let origin: String
    /// From another site than the page (an embedded frame).
    let embedded: Bool
    let offerBlock: Bool
    private var handler: ((BrowserPromptAnswer) -> Void)?

    init(tab: UUID, kind: Kind, origin: String, embedded: Bool = false, offerBlock: Bool = false, handler: @escaping (BrowserPromptAnswer) -> Void) {
        self.tab = tab; self.kind = kind; self.origin = origin; self.embedded = embedded; self.offerBlock = offerBlock; self.handler = handler
    }

    var isDialog: Bool {
        switch kind {
        case .alert, .confirm, .text: true
        default: false
        }
    }

    var answered: Bool { handler == nil }

    func resolve(_ answer: BrowserPromptAnswer) {
        guard let handler else { return }
        self.handler = nil
        handler(answer)
    }
}

extension BrowserModel {
    static let promptsPerTab = 8

    // MARK: Prompts

    /// The question to show now: the focused pane's first, then the other pane's.
    var visiblePrompt: BrowserPrompt? {
        for id in [selectedTab] + (splitPartner.map { [$0] } ?? []) {
            if let first = prompts[id]?.first { return first }
        }
        return nil
    }

    func enqueue(_ prompt: BrowserPrompt) {
        var list = prompts[prompt.tab] ?? []
        guard browsingAvailable, list.count < Self.promptsPerTab, tab(prompt.tab) != nil else { prompt.resolve(.dismissed); return }
        list.append(prompt)
        prompts[prompt.tab] = list
    }

    func answer(_ prompt: BrowserPrompt, _ answer: BrowserPromptAnswer) {
        if var list = prompts[prompt.tab] {
            list.removeAll { $0.id == prompt.id }
            prompts[prompt.tab] = list.isEmpty ? nil : list
        }
        if answer.blockDialogs { dialogGates[prompt.tab, default: BrowserDialogGate()].block() }
        prompt.resolve(answer)
    }

    /// Answers a tab's open questions with "dismissed" (the tab closes, unloads or leaves the page).
    func resolvePrompts(of tab: UUID, dialogsOnly: Bool = false) {
        guard let list = prompts[tab], !list.isEmpty else { return }
        let leaving = dialogsOnly ? list.filter(\.isDialog) : list
        let staying = dialogsOnly ? list.filter { !$0.isDialog } : []
        prompts[tab] = staying.isEmpty ? nil : staying
        for prompt in leaving { prompt.resolve(.dismissed) }
    }

    /// Queues a question and waits for its answer (always delivered: closing or unloading the tab answers "dismissed").
    func ask(_ kind: BrowserPrompt.Kind, tab: UUID, origin: String, embedded: Bool) async -> BrowserPromptAnswer {
        await withCheckedContinuation { (continuation: CheckedContinuation<BrowserPromptAnswer, Never>) in
            MainActor.assumeIsolated {
                enqueue(BrowserPrompt(tab: tab, kind: kind, origin: origin, embedded: embedded, handler: { continuation.resume(returning: $0) }))
            }
        }
    }

    /// alert(), confirm() and prompt(): queued per tab, shown when the tab is on screen.
    func runDialog(_ kind: BrowserPrompt.Kind, frame: WKFrameInfo, in view: WKWebView, tab: UUID, completion: @escaping (BrowserPromptAnswer) -> Void) {
        guard views[tab] === view else { completion(.dismissed); return }
        var gate = dialogGates[tab] ?? BrowserDialogGate()
        let decision = gate.next()
        dialogGates[tab] = gate
        guard case .show(let offerBlock) = decision else { completion(.dismissed); return }
        let host = frame.securityOrigin.host
        let pageHost = view.url?.host ?? ""
        let embedded = !frame.isMainFrame && !host.isEmpty && shield.site(host) != shield.site(pageHost)
        enqueue(BrowserPrompt(tab: tab, kind: kind, origin: host.isEmpty ? "This page" : host, embedded: embedded, offerBlock: offerBlock, handler: completion))
    }

    // MARK: Sign-in and certificates

    private func credentialKey(_ tab: UUID, _ space: URLProtectionSpace) -> String? {
        guard let (session, _) = tabLocation(tab) else { return nil }
        return [sessions[session].id.uuidString, space.protocol ?? "", space.host.lowercased(), String(space.port), space.realm ?? "", space.authenticationMethod].joined(separator: "|")
    }

    func authenticate(_ challenge: URLAuthenticationChallenge, in view: WKWebView, tab: UUID) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard browsingAvailable, views[tab] === view else { return (.cancelAuthenticationChallenge, nil) }
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = space.serverTrust, let (session, _) = tabLocation(tab),
                  trustExceptions[sessions[session].id]?.contains(space.host.lowercased()) == true else { return (.performDefaultHandling, nil) }
            return (.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM:
            guard let key = credentialKey(tab, space) else { return (.performDefaultHandling, nil) }
            if challenge.previousFailureCount == 0, let saved = credentials[key] { return (.useCredential, saved) }
            if challenge.previousFailureCount > 0 { credentials[key] = nil }
            guard challenge.previousFailureCount < 4 else { return (.performDefaultHandling, nil) }
            let kind = BrowserPrompt.Kind.credentials(realm: space.realm.flatMap { $0.isEmpty ? nil : String($0.prefix(200)) },
                                                      failed: challenge.previousFailureCount > 0, secure: space.receivesCredentialSecurely)
            let answer = await ask(kind, tab: tab, origin: space.host, embedded: false)
            guard browsingAvailable, answer.accepted, !answer.user.isEmpty, views[tab] === view else { return (.performDefaultHandling, nil) }
            // Kept in memory only; WebKit's own credential storage is not used.
            let credential = URLCredential(user: answer.user, password: answer.password, persistence: .none)
            if credentials.count > 200 { credentials.removeAll() }
            credentials[key] = credential
            return (.useCredential, credential)
        default:
            // Client certificates and Kerberos are not supported; the load fails with an explanation.
            return (.performDefaultHandling, nil)
        }
    }

    /// Trusts the failed page's certificate for this profile until the app quits, and loads it.
    func visitAnyway(_ tab: UUID) {
        guard let failure = pageErrors[tab], failure.canVisitAnyway, let url = failure.url, let host = url.host?.lowercased(),
              let (session, _) = tabLocation(tab) else { return }
        trustExceptions[sessions[session].id, default: []].insert(host)
        loadPage(url, in: tab)
    }

    // MARK: Permissions

    func decidePermission(_ kinds: [BrowserPermissionKind], origin: WKSecurityOrigin, frame: WKFrameInfo, in view: WKWebView, tab: UUID) async -> WKPermissionDecision {
        guard browsingAvailable, views[tab] === view, !kinds.isEmpty, let key = siteKey(for: URL(string: origin.protocol + "://" + origin.host)) else { return .deny }
        let privately = incognitoSession(containing: tab)
        let settings = siteSettings(key, privately: privately) ?? BrowserSiteSettings()
        let values = kinds.map { settings[keyPath: $0.setting] ?? .ask }
        if values.contains(.deny) { return .deny }
        let granted = visitGrants[tab] ?? []
        if zip(kinds, values).allSatisfy({ $1 == .allow || granted.contains(key + "|" + $0.rawValue) }) { return .grant }
        let pageSite = siteKey(for: view.url)
        let answer = await ask(.permission(kinds), tab: tab, origin: origin.host, embedded: pageSite != key)
        guard browsingAvailable, views[tab] === view else { return .deny }
        switch answer.permission {
        case .allow where answer.accepted:
            changeSite(key, privately: privately) { site in for kind in kinds { site[keyPath: kind.setting] = .allow } }
            return .grant
        case .allowWhileVisiting where answer.accepted:
            for kind in kinds { visitGrants[tab, default: []].insert(key + "|" + kind.rawValue) }
            return .grant
        default:
            // A remembered "Don't Allow" needs an explicit answer; dismissing only declines this request.
            if answer.accepted { changeSite(key, privately: privately) { site in for kind in kinds { site[keyPath: kind.setting] = .deny } } }
            return .deny
        }
    }

    // MARK: Links to other apps

    /// Whether a navigation came from the person (a link tap, a form, or a tap moments ago).
    func personStarted(_ action: WKNavigationAction, tab: UUID) -> Bool {
        if action.navigationType == .linkActivated || action.navigationType == .formSubmitted { return true }
        guard let activation = shieldTabs[tab]?.activation else { return false }
        return Self.now - activation.time < 1.5
    }

    /// mailto:, tel:, App Store and other app links: asked first when the person tapped; a page trying it on
    /// its own is stopped quietly and counted as a blocked redirect (the old "Bad URL" source, B-82).
    func openExternal(_ url: URL, kind: BrowserLinkKind, action: WKNavigationAction, in view: WKWebView, tab: UUID) {
        guard views[tab] === view else { return }
        let person = personStarted(action, tab: tab) && visibleTabs.contains(tab)
        switch kind {
        case .intent(let fallback):
            if person, let fallback { loadPage(fallback, in: tab) }
        case .app(let app) where person:
            let host = Self.sourceFrame(action)?.securityOrigin.host ?? view.url?.host ?? "This page"
            enqueue(BrowserPrompt(tab: tab, kind: .openApp(url, app), origin: host, handler: { [weak self] answer in
                guard answer.accepted else { return }
                UIApplication.shared.open(url, options: [:]) { opened in
                    guard !opened else { return }
                    MainActor.assumeIsolated {
                        guard let self, self.browsingAvailable, self.tab(tab) != nil else { return }
                        self.error = "No app on this iPad can open that link."
                    }
                }
            }))
        default:
            shieldTabs[tab, default: ShieldTabState()].stats.redirects += 1
            shieldTotal &+= 1
            publishShieldStats(immediately: false)
        }
    }

    // MARK: Failures

    func loadFailed(_ error: Error, in view: WKWebView, tab: UUID, provisional: Bool) {
        guard views[tab] === view else { return }
        let value = error as NSError
        let person = provisional && userNavigations.contains(tab)
        let showing = !provisional || view.backForwardList.currentItem != nil
        let failing = value.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? value.userInfo["NSErrorFailingURLKey"] as? URL
        let response = BrowserFailureResponse.respond(domain: value.domain, code: value.code, userInitiated: person, showingPage: showing)
        if provisional { userNavigations.remove(tab) }
        switch response {
        case .ignore:
            shieldLog.debug("load failure ignored \(value.domain, privacy: .public) \(value.code, privacy: .public)")
        case .blockedPage:
            recordBlockedPage(failing, in: view, tab: tab)
        case .page(let kind):
            let trust = value.userInfo[NSURLErrorFailingURLPeerTrustErrorKey] != nil
            var canVisit = false
            if case .insecure(true) = kind { canVisit = trust && failing.map(Self.allowed) == true }
            pageErrors[tab] = BrowserPageError(kind: kind, url: failing ?? pageURL(tab), detail: value.localizedDescription, canVisitAnyway: canVisit)
        case .banner(let kind):
            let search = kind == .badAddress ? failing.map { $0.absoluteString }.flatMap { $0.utf8.count <= 300 ? $0 : nil } : nil
            let title = kind == .badAddress ? "That address can’t be opened in the browser." : (BrowserPageError(kind: kind, detail: "").title + ".")
            showBanner(tab, BrowserBanner(title: title, symbol: "exclamationmark.triangle", url: failing, search: search, retry: kind != .badAddress))
        }
    }

    /// The page's content process ended: the visible page reloads once; a second end within a minute shows an error.
    func contentProcessEnded(_ view: WKWebView, tab: UUID) {
        guard views[tab] === view else { return }
        resolvePrompts(of: tab)
        let now = Self.now
        if visibleTabs.contains(tab), (delegates[tab]?.lastCrash).map({ now - $0 > 60 }) ?? true, pageURL(tab) != nil {
            delegates[tab]?.lastCrash = now
            reload(tab)
        } else {
            pageErrors[tab] = BrowserPageError(kind: nil, url: pageURL(tab), detail: "", crashed: true)
        }
    }

    func showBanner(_ tab: UUID, _ banner: BrowserBanner) {
        banners[tab] = banner
        bannerTimers[tab]?.cancel()
        bannerTimers[tab] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.banners[tab] = nil
            self?.bannerTimers[tab] = nil
        }
    }

    func dismissBanner(_ tab: UUID) {
        bannerTimers.removeValue(forKey: tab)?.cancel()
        if banners[tab] != nil { banners[tab] = nil }
    }

    func searchInstead(_ text: String, tab: UUID) {
        dismissBanner(tab)
        guard let url = preferences.searchEngine.search(text) else { return }
        loadPage(url, in: tab)
    }

    // MARK: Page inspection (Reader, site icon, overscroll)

    /// One small script per finished page in its own content world: article check, icon address, and
    /// whether the page owns overscroll (then pull to refresh stays off).
    func inspectPage(_ view: WKWebView, tab: UUID, url: URL, privately: Bool) {
        let generation = documentGeneration[tab, default: 0]
        view.callAsyncJavaScript(ReaderScript.probe, arguments: [:], in: nil, in: ReaderScript.world) { [weak self, weak view] result in
            guard let self, let view, self.browsingAvailable, self.views[tab] === view, self.documentGeneration[tab, default: 0] == generation, view.url == url, case .success(let value) = result,
                  let info = value as? [String: Any] else { return }
            if info["reader"] as? Bool == true { self.readerAvailable.insert(tab) } else { self.readerAvailable.remove(tab) }
            self.delegates[tab]?.setPullToRefresh(pageAllows: info["overscroll"] as? Bool != true)
            if !privately, let host = url.host {
                let icon = (info["icon"] as? String).flatMap { $0.utf8.count <= 2_048 ? URL(string: $0) : nil }.flatMap { Self.allowed($0) ? $0 : nil }
                self.icons.load(host: host, icon: icon, page: url)
            }
            if info["reader"] as? Bool == true, self.siteSettings(self.siteKey(for: url), privately: privately)?.reader == true, self.readerArticles[tab] == nil {
                self.showReader(tab)
            }
        }
    }

    /// Pictures of a page as it looks now, below the bars: a small one for its card, and a large one for
    /// the moves between pages (memory only). Returns the large one.
    @discardableResult func captureNow(_ id: UUID) -> UIImage? {
        guard let view = views[id], view.window != nil, view.url != nil, tab(id) != nil else { return nil }
        let top = min(view.obscuredContentInsets.top, view.bounds.height / 2)
        let size = CGSize(width: view.bounds.width, height: view.bounds.height - top)
        guard size.width > 40, size.height > 40 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = max(1, view.traitCollection.displayScale * 0.75)
        let background = UIColor.systemBackground.resolvedColor(with: view.traitCollection)
        let large = UIGraphicsImageRenderer(size: size, format: format).image { context in
            background.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            view.drawHierarchy(in: CGRect(x: 0, y: -top, width: view.bounds.width, height: view.bounds.height), afterScreenUpdates: false)
        }
        let width = min(420, size.width), scale = width / size.width
        format.scale = 2
        let small = UIGraphicsImageRenderer(size: CGSize(width: width, height: min(size.height * scale, width * 0.75)), format: format).image { _ in
            large.draw(in: CGRect(x: 0, y: 0, width: width, height: size.height * scale))
        }
        snapshots.store(small, large: large, for: id)
        return large
    }

    // MARK: Link and image actions

    /// Loads the page again from the website, past every cache.
    func reloadFromOrigin(_ id: UUID) {
        guard let view = liveWebView(id), view.url != nil else { return }
        userNavigations.insert(id)
        markExpected(id, reload: true)
        view.reloadFromOrigin()
    }

    func scrollToTop(_ id: UUID) {
        guard let scroll = views[id]?.scrollView else { return }
        scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: -scroll.contentInset.top), animated: true)
    }

    func printPage(_ id: UUID) {
        guard let view = views[id], view.url != nil else { return }
        let controller = UIPrintInteractionController()
        let info = UIPrintInfo.printInfo()
        info.jobName = tab(id)?.title ?? "Web Page"
        info.outputType = .general
        controller.printInfo = info
        controller.printFormatter = view.viewPrintFormatter()
        controller.present(from: CGRect(x: view.bounds.maxX - 60, y: 1, width: 1, height: 1), in: view, animated: true)
    }

    func openInNewTab(_ url: URL, background: Bool) {
        guard Self.allowed(url) else { return }
        guard tabs.count < Self.tabLimit else { error = "This session has reached its \(Self.tabLimit)-tab limit."; return }
        let opener = selectedTab
        insertTab(BrowserTab(title: url.host ?? "New Tab", address: url.absoluteString, group: activeTab.group, opener: opener), after: opener, select: !background)
    }

    func downloadLinked(_ url: URL, page: URL?, tab: UUID) {
        guard Self.allowed(url), tabLocation(tab) != nil else { return }
        if BrowserMediaKind.from(url: url).isManifest { chooseStream(url, page: page, title: self.tab(tab)?.title, tab: tab, record: false); return }
        startDownload(url, page: page, tab: tab, webFallback: true)
    }

    /// Read only this tab's profile. A serial delegate appends Data chunks off the
    /// UI thread; neither an absent Content-Length nor a compressed response can
    /// grow past the cap. Cell previews never reserve the 64 MiB export budget.
    func imageData(_ url: URL, tab: UUID, page: URL?, preview: Bool = false) async throws -> Data {
        guard browsingAvailable, let view = views[tab] else { throw CancellationError() }
        let maximum = (preview ? 12 : 64) * 1_048_576
        let gate = imageGate
        try await gate.acquire(urgent: !preview)
        defer { Task { await gate.release() } }
        try Task.checkCancellation()
        guard browsingAvailable, views[tab] === view else { throw CancellationError() }
        if url.scheme?.lowercased() == "data" {
            let result = try await Self.inlineImage(url, maximum: maximum)
            try Task.checkCancellation()
            guard browsingAvailable, views[tab] === view else { throw CancellationError() }
            return result
        }
        guard Self.allowed(url), let store = dataStore(forTab: tab)?.httpCookieStore else { throw FMError.invalidData }
        let cookies = await Self.cookies(from: store)
        try Task.checkCancellation()
        guard browsingAvailable, views[tab] === view else { throw CancellationError() }
        let client = imageHTTP ?? BoundedHTTPClient(cookies: [])
        imageHTTP = client
        let context = DownloadContext(page: page, userAgent: userAgents[tab])
        let (data, response) = try await client.image(URLRequest(url: url), maximum: maximum, cookies: cookies, context: context)
        try Task.checkCancellation()
        guard browsingAvailable, views[tab] === view else { throw CancellationError() }
        guard (200..<300).contains(response.statusCode) else { throw FMError.invalidData }
        return data
    }

    private nonisolated static func inlineImage(_ url: URL, maximum: Int) async throws -> Data {
        let text = url.absoluteString
        guard text.utf8.count <= min(48 * 1_048_576, maximum * 2),
              let comma = text.firstIndex(of: ","), text[..<comma].lowercased().hasPrefix("data:image/"),
              text[..<comma].lowercased().hasSuffix(";base64") else { throw FMError.invalidData }
        let raw = text[text.index(after: comma)...]
        let base64 = raw.contains("%") ? String(raw).removingPercentEncoding : String(raw)
        guard let base64, let data = Data(base64Encoded: base64), !data.isEmpty, data.count <= maximum else { throw FMError.invalidData }
        return data
    }

    private nonisolated static func originalImageType(_ data: Data) async throws -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0, let type = CGImageSourceGetType(source) as String?,
              UTType(type)?.conforms(to: .image) == true else { throw FMError.invalidData }
        return type
    }

    /// No external write is admitted after the tab closes or the private vault
    /// locks, including if a Photos authorization dialog completed in between.
    @discardableResult func exportImage(_ url: URL, tab: UUID, page: URL?,
                                        prepare: @escaping @MainActor () async throws -> Void = {},
                                        submit: @escaping @MainActor (Data, String) async throws -> Void,
                                        success: String? = nil) -> Task<Void, Never>? {
        guard browsingAvailable, let view = views[tab] else { return nil }
        guard imageExports.count < 4 else { error = "Finish the current image exports before starting another."; return nil }
        let id = UUID()
        let task = Task { [weak self, weak view] in
            defer { self?.imageExports[id] = nil }
            do {
                try Task.checkCancellation()
                try await prepare()
                try Task.checkCancellation()
                guard let self, let view, self.browsingAvailable, self.views[tab] === view else { return }
                let data = try await self.imageData(url, tab: tab, page: page)
                let type = try await Self.originalImageType(data)
                try Task.checkCancellation()
                guard self.browsingAvailable, self.views[tab] === view else { return }
                try await submit(data, type)
                if let success, self.browsingAvailable, self.views[tab] === view {
                    self.showBanner(tab, BrowserBanner(title: success, symbol: "photo.badge.checkmark"))
                }
            } catch {
                if !Task.isCancelled, let self, let view, self.browsingAvailable, self.views[tab] === view {
                    self.error = "Image export stopped: " + error.localizedDescription
                }
            }
        }
        imageExports[id] = (tab, task)
        return task
    }

    func cancelImageExports(in tab: UUID? = nil) {
        for (id, item) in imageExports where tab == nil || item.tab == tab {
            item.task.cancel(); imageExports[id] = nil
        }
    }

    func saveImageToPhotos(_ url: URL, tab: UUID, page: URL?) {
        exportImage(url, tab: tab, page: page, prepare: {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                throw FMError.unsupported("Allow File Manager to add photos in Settings › Privacy › Photos, then try again.")
            }
        }, submit: { data, _ in
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
        }, success: "Saved to Photos.")
    }

    func copyImage(_ url: URL, tab: UUID, page: URL?) {
        exportImage(url, tab: tab, page: page, submit: { data, type in
            // Keep animated and high-resolution originals; no UIImage rasterization.
            UIPasteboard.general.setData(data, forPasteboardType: type)
        })
    }

    // MARK: Reader

    func showReader(_ tab: UUID? = nil) {
        let id = tab ?? selectedTab
        guard let view = views[id], let url = view.url, Self.allowed(url) else { return }
        let generation = documentGeneration[id, default: 0]
        view.callAsyncJavaScript(ReaderScript.extract, arguments: [:], in: nil, in: ReaderScript.world) { [weak self, weak view] result in
            guard let self, let view, self.browsingAvailable, self.views[id] === view, self.documentGeneration[id, default: 0] == generation, view.url == url else { return }
            guard case .success(let value) = result, let article = ReaderArticle(value, url: url) else {
                self.error = "Reader couldn’t find an article on this page."
                return
            }
            self.readerArticles[id] = article
            self.resetBars()
        }
    }

    func closeReader(_ tab: UUID? = nil) { readerArticles[tab ?? selectedTab] = nil }

    func toggleReader(_ tab: UUID? = nil) {
        let id = tab ?? selectedTab
        if readerArticles[id] != nil { closeReader(id) } else { showReader(id) }
    }

    func changeReaderStyle(_ change: (inout ReaderStyle) -> Void) {
        var style = preferences.reader
        change(&style)
        style.size = min(ReaderStyle.sizes.upperBound, max(ReaderStyle.sizes.lowerBound, style.size))
        if style != preferences.reader { changePreference(\.reader, to: style) }
    }

    // MARK: Bookmarks

    func bookmark(for tab: UUID) -> BrowserBookmark? { pageURL(tab).flatMap { bookmarks.bookmarks(address: $0.absoluteString).first } }

    @discardableResult
    private func editBookmarks<T>(_ change: (inout BookmarkTree) throws -> T) -> T? {
        var tree = bookmarks
        do {
            let result = try change(&tree)
            if tree != bookmarks { bookmarks = tree; save(.library) }
            return result
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func addBookmark(title: String, address: String, in folder: UUID?) -> UUID? {
        editBookmarks { try $0.add(title: title, address: address, in: folder) }
    }

    @discardableResult
    func newBookmarkFolder(_ title: String, in parent: UUID?) -> UUID? { editBookmarks { try $0.addFolder(title: title, in: parent) } }
    /// Title, URL and destination from one editor save form one mutation.
    /// A stale or invalid destination cannot commit a rename by itself.
    func editBookmark(_ id: UUID, title: String, address: String?, folder: UUID?) {
        editBookmarks { tree in
            try tree.update(id, title: title, address: address)
            if tree.item(id)?.parent != folder { try tree.move(id, to: folder) }
        }
    }

    /// A bookmark or folder dropped in the bookmarks: into `parent`, between its rows at `index` (nil: at the
    /// end). Only this browser's own drags count; a folder dropped into itself is simply put back.
    @discardableResult
    func dropBookmarks(_ drags: [BookmarkDrag], in parent: UUID?, atListed index: Int?) -> Bool {
        guard browsingAvailable, !drags.isEmpty, drags.allSatisfy({ $0.owner == tabDragToken }),
              !bookmarks.path(to: parent).contains(where: { item in drags.contains { $0.id == item.id } }) else { return false }
        return editBookmarks { try $0.place(drags.map(\.id), in: parent, atListed: index) } != nil
    }
    func deleteBookmark(_ id: UUID) { deleteBookmarks([id]) }
    func deleteBookmarks(_ ids: Set<UUID>) { editBookmarks { try $0.remove(ids) } }

    // MARK: History and browsing data

    func deleteHistory(_ ids: Set<UUID>) {
        history.remove(ids: ids)
        save(.history)
    }

    /// Clears the current session's history from `since` on (nil: all of it).
    func clearHistory(since: Date? = nil) {
        history.remove(session: selectedSession, since: since)
        clearRecentlyClosed(selectedSession, since: since)
        if !incognito { save(.history) }
    }

    static let cacheTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache, WKWebsiteDataTypeOfflineWebApplicationCache]

    /// Clears what the person picked in the chosen profiles, from `since` on. Bookmarks are never touched.
    func clearBrowsingData(profiles: [UUID], since: Date?, history clearHistory: Bool, siteData: Bool, cache: Bool) async {
        var types = Set<String>()
        if siteData { types.formUnion(WKWebsiteDataStore.allWebsiteDataTypes().subtracting(Self.cacheTypes)) }
        if cache { types.formUnion(Self.cacheTypes) }
        let start = since ?? .distantPast
        let unique = Set(profiles)
        var pending: [UUID: UUID] = [:]
        // Apply all user-selected erasures before yielding once; an immediate vault lock must
        // checkpoint the cleared snapshot, not whichever profile an asynchronous call reached.
        for profile in unique {
            if clearHistory {
                history.remove(session: profile, since: since)
                clearRecentlyClosed(profile, since: since)
            }
            if siteData {
                trustExceptions[profile] = nil
                credentials = credentials.filter { !$0.key.hasPrefix(profile.uuidString) }
                pending[profile] = beginVaultPurge(profile)
            }
        }
        for profile in unique {
            defer { finishVaultPurge(pending[profile], profile: profile) }
            guard !types.isEmpty, let store = storeToErase(profile) else { continue }
            await awaitProfileCookies(profile)
            let cutoff = privateLibrary && siteData ? Date.distantPast : start
            await store.removeData(ofTypes: types, modifiedSince: cutoff)
        }
        if clearHistory { save(.history) }
        snapshots.removeAll()
        if browsingAvailable, siteData, unique.contains(selectedSession) {
            for id in visibleTabs where pageURL(id) != nil { reload(id) }
        }
    }

    struct WebsiteRecord: Identifiable {
        var id: String { displayName }
        var displayName: String
        var dataTypes: Set<String>
        var native: [WKWebsiteDataRecord] = []
    }

    func websiteRecords(_ profile: UUID) async -> [WebsiteRecord] {
        guard let store = profileStore(profile) else { return [] }
        await awaitProfileCookies(profile)
        let native = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        var rows: [String: WebsiteRecord] = [:]
        for record in native {
            let key = record.displayName
            var row = rows[key] ?? WebsiteRecord(displayName: key, dataTypes: [])
            row.dataTypes.formUnion(record.dataTypes)
            row.native.append(record)
            rows[key] = row
        }
        for host in vaultStoredHosts(profile) {
            let site = shield.site(host)
            rows[site, default: WebsiteRecord(displayName: site, dataTypes: [])].dataTypes.insert(WKWebsiteDataTypeLocalStorage)
        }
        return Array(rows.values)
    }

    func removeWebsiteRecords(_ records: [WebsiteRecord], profile: UUID) async {
        guard !records.isEmpty else { return }
        let hosts = Set(records.map(\.displayName))
        let pending = beginVaultPurge(profile, hosts: hosts)
        if let store = storeToErase(profile) {
            await awaitProfileCookies(profile)
            let native = records.flatMap(\.native)
            if !native.isEmpty { await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: native) }
        }
        finishVaultPurge(pending, profile: profile)
        let rule = BrowserStoragePurge(hosts: hosts)
        if browsingAvailable, selectedSession == profile {
            for id in visibleTabs where pageURL(id)?.host.map(rule.matches) == true { reload(id) }
        }
    }
}
