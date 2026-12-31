import UIKit
import WebKit
import FileManagerCore

/// A page the native downloader opens for itself, out of sight and without sound: with the profile, sign-ins and
/// content blocking of the browser that asked, and nothing made for single sites. It either tells what videos the
/// page has, or passes on what the page's player loads. It never leaves the page, opens windows or saves files.
@MainActor final class PageVisitor: NSObject {
    private let view: WKWebView
    private let model: BrowserModel
    private let sessionID: UUID
    private let store: WKWebsiteDataStore
    private var ownsProfile: Bool { !ended && model.browsingAvailable && model.stores[sessionID] === store }
    private var collector: PlayerCollector?
    private var links: [MediaLink] = [], captions: [ExtractedSubtitle] = []
    private var protection: String?, player = false
    private var changed = Date(), failure: Error?, loaded = false, ended = false
    /// The address turned out to be a file.
    private var file = false
    private let begun = Date()
    private var moves = 0
    /// When its last document had loaded.
    private var arrived = Date()

    /// What videos a page has. Waits until its player has shown where they come from.
    static func read(_ visit: PageVisit, in model: BrowserModel) async throws -> PageFindings {
        let visitor = try await PageVisitor(visit, model: model, from: nil, collector: nil)
        defer { visitor.close() }
        return try await visitor.look(visit.page)
    }
    /// Plays a page's video from `from` until the collector has what it needs.
    static func play(_ visit: PageVisit, from: Double, into collector: PlayerCollector, in model: BrowserModel) async throws {
        let visitor = try await PageVisitor(visit, model: model, from: from, collector: collector)
        defer { visitor.close() }
        visitor.view.load(URLRequest(url: visit.page))
        while true {
            try await Task.sleep(for: .milliseconds(500))
            guard visitor.ownsProfile else { throw FMError.locked }
            if let failure = visitor.failure { throw failure }
        }
    }

    /// Hands over a page once it has loaded and come to rest, for as long as `body` works with it. Its players stay still.
    static func hold<Value>(_ visit: PageVisit, in model: BrowserModel, progress: (Double) -> Void, _ body: (WKWebView) async throws -> Value) async throws -> Value {
        let visitor = try await PageVisitor(visit, model: model, from: nil, collector: nil, still: true)
        defer { visitor.close() }
        visitor.view.load(URLRequest(url: visit.page))
        while true {
            try await Task.sleep(for: .milliseconds(200))
            guard visitor.ownsProfile else { throw FMError.locked }
            if let failure = visitor.failure { throw failure }
            if visitor.file { throw FMError.unsupported("This address is a file, not a page. Download it instead.") }
            progress(visitor.view.estimatedProgress)
            let time = Date().timeIntervalSince(visitor.begun)
            if visitor.loaded, Date().timeIntervalSince(visitor.arrived) > 0.6 { break }
            // Something small that never arrives must not keep a page that is there.
            if time > 25 {
                guard visitor.view.url != nil, visitor.view.estimatedProgress > 0.4 else { throw URLError(.timedOut) }
                break
            }
        }
        let result = try await body(visitor.view)
        try Task.checkCancellation()
        guard visitor.ownsProfile else { throw FMError.locked }
        return result
    }

    /// The compiled lists the browser would use for this page.
    static func installLists(for page: URL, session: UUID, of model: BrowserModel, in controller: WKUserContentController) {
        model.ensureShield()
        let privately = model.profile(session)?.incognito == true
        let effective = model.effectiveShield(for: page, privately: privately)
        guard effective.shields else { return }
        let kinds = BrowserModel.listKinds(effective)
        for entry in model.shield.installableLists where kinds.contains(entry.kind) { controller.add(entry.list) }
    }
    /// Pages work fully only in a window: this one lies behind everything the app shows.
    static func placeBehind(_ view: WKWebView, of model: BrowserModel) {
        guard model.browsingAvailable else { return }
        let window: UIWindow?
        if let visitWindow = model.visitWindow { window = visitWindow() }
        else { window = model.views[model.selectedTab]?.window ?? model.views.values.lazy.compactMap(\.window).first }
        // A detached web view is preferable to inserting private content into another scene (or its HUD).
        guard let window, window.windowLevel == .normal, !window.isHidden else { return }
        window.insertSubview(view, at: 0)
    }

    private init(_ visit: PageVisit, model: BrowserModel, from: Double?, collector: PlayerCollector?, still: Bool = false) async throws {
        let session = visit.session ?? model.selectedSession
        guard model.browsingAvailable, let store = model.dataStore(for: session) else { throw FMError.locked }
        await model.awaitProfileCookies(session)
        try Task.checkCancellation()
        guard model.browsingAvailable, model.stores[session] === store, let profile = model.profile(session) else { throw FMError.locked }
        self.model = model; self.collector = collector; self.sessionID = session; self.store = store
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        configuration.applicationNameForUserAgent = BrowserIdentity.desktopName
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = still ? .all : []
        configuration.dataDetectorTypes = []
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        let effective = model.effectiveShield(for: visit.page, privately: profile.incognito == true), controller = configuration.userContentController
        var world = ShieldScripts.PageWorld(muted: true)
        world.refusesPasskeys = true
        world.defended = effective.shields && effective.antiAdblock
        controller.addUserScript(ShieldScripts.pageWorld(world))
        if !still { controller.addUserScript(ShieldScripts.player(capture: collector != nil, from: from ?? 0)) }
        Self.installLists(for: visit.page, session: session, of: model, in: controller)
        // Players choose the quality by the size they are shown in, never smaller than a page for computers.
        let lines = min(2160, max(1152, visit.height ?? 2160)), height = CGFloat(lines) / max(1, UITraitCollection.current.displayScale)
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: max(1024, height * 16 / 9), height: height), configuration: configuration)
        super.init()
        if let agent = visit.userAgent, agent != BrowserIdentity.desktopAgent { view.customUserAgent = agent }
        controller.add(self, name: "media")
        controller.addScriptMessageHandler(self, contentWorld: .page, name: "player")
        view.navigationDelegate = self
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        Self.placeBehind(view, of: model)
    }

    private func close() {
        ended = true
        view.stopLoading(); view.navigationDelegate = nil
        let controller = view.configuration.userContentController
        controller.removeAllScriptMessageHandlers(); controller.removeAllUserScripts(); controller.removeAllContentRuleLists()
        view.pauseAllMediaPlayback(completionHandler: nil)
        view.removeFromSuperview()
    }

    private func look(_ page: URL) async throws -> PageFindings {
        view.load(URLRequest(url: page))
        while true {
            try await Task.sleep(for: .milliseconds(500))
            guard ownsProfile else { throw FMError.locked }
            if let failure { throw failure }
            let time = Date().timeIntervalSince(begun), quiet = Date().timeIntervalSince(changed)
            if loaded, Int(time * 2) % 4 == 0 { _ = try? await view.evaluateJavaScript(BrowserMediaScript.call("scan")) }
            let stream = links.contains { $0.kind.isManifest }, file = links.contains { !$0.kind.isManifest && $0.priority >= 8 }
            // A playlist says it all; a file may be followed by more sizes, and memory players by a playlist.
            if stream && quiet > 1.5 || file && quiet > 3 || player && quiet > 5 { break }
            if loaded && quiet > 14 || time > 40 { break }
        }
        var found = PageFindings()
        found.media = links.filter { $0.kind != .blob }.map(\.item)
        found.captions = captions; found.protection = protection; found.player = player
        let facts = await PageFacts.read(view)
        try Task.checkCancellation()
        guard ownsProfile else { throw FMError.locked }
        let related = await PageFacts.related(view)
        try Task.checkCancellation()
        guard ownsProfile else { throw FMError.locked }
        found.title = facts.title; found.author = facts.author; found.picture = facts.picture; found.duration = facts.duration; found.related = related
        return found
    }
}

extension PageVisitor: WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard ownsProfile, message.webView === view, message.name == "media", let batch = message.body as? [String: Any] else { return }
        var new = false
        for link in BrowserModel.mediaLinks(batch, frame: message.frameInfo, page: view.url, title: view.title) { new = BrowserModel.insert(link, into: &links) || new }
        for caption in BrowserModel.captions(batch) where !captions.contains(where: { $0.url == caption.url }) && captions.count < 60 { captions.append(caption); new = true }
        if batch["playbackOnly"] as? Bool == true, !player { player = true; new = true }
        if let system = batch["drm"] as? String, protection == nil { protection = BrowserModel.keySystemName(String(system.prefix(80))); new = true }
        if new { changed = Date() }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        guard ownsProfile, message.webView === view, message.name == "player", let collector, let body = message.body as? [String: Any], let event = body["event"] as? String else { replyHandler(["stop": true], nil); return }
        func number(_ name: String) -> Double {
            guard let value = (body[name] as? NSNumber)?.doubleValue, value.isFinite else { return 0 }
            return value
        }
        var note = PlayerMessage()
        note.frame = String((body["frame"] as? String ?? "").prefix(40)); note.event = event
        note.buffer = (body["buffer"] as? NSNumber)?.intValue ?? 0; note.source = (body["source"] as? NSNumber)?.intValue ?? 0
        note.offset = number("offset"); note.duration = number("duration"); note.buffered = number("buffered"); note.idle = Int(clamping: Int64(min(1e6, max(0, number("idle")))))
        note.text = body["data"] as? String
        Task { [weak self] in
            guard self?.ownsProfile == true else { replyHandler(["stop": true], nil); return }
            let answer = await collector.receive(note)
            guard self?.ownsProfile == true else { replyHandler(["stop": true], nil); return }
            var reply: [String: Any] = [:]
            if answer.stop { reply["stop"] = true }
            if let seek = answer.seek { reply["seek"] = seek }
            replyHandler(reply, nil)
        }
    }
}

extension PageVisitor: WKNavigationDelegate {
    static func sameVisitSite(_ target: URL?, as current: URL?, suffixes: PublicSuffixList?) -> Bool {
        guard let target, let current, HTTPPolicy.allowed(target), HTTPPolicy.allowed(current),
              current.scheme?.lowercased() != "https" || target.scheme?.lowercased() == "https",
              let th = target.host, let ch = current.host, th.utf8.count <= 254, ch.utf8.count <= 254 else { return false }
        let a = PublicSuffixList.normalize(th), b = PublicSuffixList.normalize(ch)
        if a == b { return true }
        // A last-two-label comparison treated unrelated .co.uk sites and hosted tenants as one.
        // Until the full bundled suffix list is ready, only an exact host is eligible.
        guard let suffixes, let lhs = suffixes.registrableDomain(a), let rhs = suffixes.registrableDomain(b) else { return false }
        return lhs == rhs
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard ownsProfile, webView === view else { return decisionHandler(.cancel) }
        let scheme = action.request.url?.scheme?.lowercased() ?? ""
        guard action.targetFrame != nil, !action.shouldPerformDownload, ["http", "https", "about", "blob", "data"].contains(scheme) else { return decisionHandler(.cancel) }
        guard action.targetFrame?.isMainFrame == true, loaded else { return decisionHandler(action.targetFrame?.isMainFrame == true && action.navigationType == .linkActivated ? .cancel : .allow) }
        // Some pages go on to the real one by themselves. Presses on the player must not lead anywhere else.
        guard action.navigationType == .other, links.isEmpty, !player, moves < 4, Date().timeIntervalSince(begun) < 15,
              Self.sameVisitSite(action.request.url, as: webView.url, suffixes: model.shield.suffixesReady ? model.shield.suffixes : nil) else { return decisionHandler(.cancel) }
        moves += 1; loaded = false
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        guard ownsProfile, webView === view else { return decisionHandler(.cancel) }
        if response.isForMainFrame, let url = response.response.url, BrowserModel.allowed(url) {
            // The address is the video itself.
            if let http = response.response as? HTTPURLResponse, http.statusCode >= 400 {
                failure = HTTPStatusError(status: http.statusCode, retryAfter: nil); return decisionHandler(.cancel)
            }
            let kind = BrowserModel.responseMediaKind(response.response)
            if kind != .other {
                _ = BrowserModel.insert(MediaLink(url: url, kind: kind, title: url.lastPathComponent, page: nil, mime: response.response.mimeType, size: BrowserModel.resourceLength(response.response), priority: 22), into: &links)
                loaded = true; file = true; return decisionHandler(.cancel)
            }
        }
        if response.isForMainFrame, !response.canShowMIMEType { file = true }
        decisionHandler(response.canShowMIMEType ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true; arrived = Date(); changed = max(changed, Date().addingTimeInterval(-8)) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { stopped(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { stopped(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failure = failure ?? URLError(.networkConnectionLost) }

    private func stopped(_ error: Error) {
        // A cancelled load is the file the page turned out to be, or the page going on to another address.
        let code = (error as NSError).code
        guard code != NSURLErrorCancelled, code != 102, !loaded else { return }
        failure = failure ?? error
    }
}

/// What a page says about its video, and the videos it links to.
struct PageFacts: Equatable {
    var title: String?, author: String?, picture: URL?, duration: Double?

    @MainActor static func read(_ view: WKWebView) async -> PageFacts {
        struct Raw: Decodable { var title: String?, author: String?, picture: String?, duration: Double? }
        guard let raw = await decoded(view, "facts", as: Raw.self) else { return PageFacts(title: view.title.flatMap { $0.isEmpty ? nil : $0 }) }
        func text(_ value: String?) -> String? { value.flatMap { $0.isEmpty ? nil : String($0.prefix(300)) } }
        return PageFacts(title: text(raw.title), author: text(raw.author), picture: raw.picture.flatMap(URL.init(string:)).flatMap { BrowserModel.allowed($0) ? $0 : nil },
                         duration: raw.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
    }
    @MainActor static func related(_ view: WKWebView) async -> [PageVideoLink] {
        struct Raw: Decodable { var url: String, title: String, picture: String?, duration: Double? }
        return (await decoded(view, "related", as: [Raw].self) ?? []).prefix(500).compactMap { raw in
            guard let url = URL(string: raw.url), BrowserModel.allowed(url) else { return nil }
            return PageVideoLink(url: url, title: String(raw.title.prefix(300)), picture: raw.picture.flatMap(URL.init(string:)).flatMap { BrowserModel.allowed($0) ? $0 : nil },
                                 duration: raw.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
        }
    }
    @MainActor private static func decoded<Value: Decodable>(_ view: WKWebView, _ name: String, as type: Value.Type) async -> Value? {
        guard let text = try? await view.evaluateJavaScript("JSON.stringify(\(BrowserMediaScript.call(name)) ?? null)") as? String, text.utf8.count < 2_000_000 else { return nil }
        return try? JSONDecoder().decode(Value.self, from: Data(text.utf8))
    }
}
