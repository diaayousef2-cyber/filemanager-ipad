import SwiftUI
import WebKit
import FileManagerCore

/// A full error page in place of a tab's content.
struct BrowserPageError: Equatable {
    var kind: BrowserFailureKind?
    var url: URL?
    var detail: String
    /// The content process ended more than once in a short time.
    var crashed = false
    /// A frame reported unsent input before its page ended. The text itself was never collected.
    var interruptedDraft = false
    /// The certificate can be trusted for this app session.
    var canVisitAnyway = false

    var title: String {
        if interruptedDraft { return "This Page Had Unsent Changes" }
        if crashed { return "This Page Keeps Closing" }
        switch kind {
        case .offline: return "You’re Offline"
        case .hostNotFound: return "Server Not Found"
        case .cannotConnect: return "Can’t Connect to the Server"
        case .timedOut: return "The Server Didn’t Respond"
        case .connectionLost: return "The Connection Was Lost"
        case .tooManyRedirects: return "Too Many Redirects"
        case .badServerResponse: return "The Server Sent a Bad Response"
        case .insecure: return "This Connection Isn’t Private"
        case .clientCertificate: return "This Site Needs a Certificate"
        case .badAddress: return "This Address Can’t Be Opened"
        case .other, nil: return "Page Unavailable"
        }
    }

    var symbol: String {
        if interruptedDraft { return "square.and.pencil" }
        if crashed { return "exclamationmark.triangle" }
        switch kind {
        case .offline: return "wifi.slash"
        case .insecure, .clientCertificate: return "lock.trianglebadge.exclamationmark"
        case .hostNotFound, .cannotConnect, .timedOut, .connectionLost: return "network.slash"
        default: return "exclamationmark.triangle"
        }
    }

    var advice: String {
        if interruptedDraft { return "The page was closed before you sent your changes. Reload when you’re ready. Your unsent text may not return." }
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

extension BrowserModel {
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
            // A stopped load, or one that became a download: the page that was there is what the tab shows.
            let downloaded = value.domain == "WebKitErrorDomain"
            if provisional { Task { [weak self, weak view] in if let view { self?.settleAddress(view, tab: tab, downloaded: downloaded) } } }
            shieldLog.debug("load failure ignored \(value.domain, privacy: .public) \(value.code, privacy: .public)")
        case .blockedPage:
            recordBlockedPage(failing, in: view, tab: tab)
        case .page(let kind):
            if let typed = assumedSecure.removeValue(forKey: tab), let failing, typed.host == failing.host, let plain = HTTPSUpgrade.fallback(from: typed, after: kind) {
                plainHosts.insert(plain.host?.lowercased() ?? "")
                loadPage(plain, in: tab)
                return
            }
            let trust = value.userInfo[NSURLErrorFailingURLPeerTrustErrorKey] != nil
            var canVisit = false
            if case .insecure(true) = kind { canVisit = trust && failing.map(Self.allowed) == true }
            pageErrors[tab] = BrowserPageError(kind: kind, url: failing ?? pageURL(tab), detail: value.localizedDescription, canVisitAnyway: canVisit)
            clearMedia(in: tab)
        case .banner(let kind):
            let search = kind == .badAddress ? failing.map { $0.absoluteString }.flatMap { $0.utf8.count <= 300 ? $0 : nil } : nil
            let title = kind == .badAddress ? "That address can’t be opened in the browser." : (BrowserPageError(kind: kind, detail: "").title + ".")
            showBanner(tab, BrowserBanner(title: title, symbol: "exclamationmark.triangle", url: failing, search: search, retry: kind != .badAddress))
            if provisional { Task { [weak self, weak view] in if let view { self?.settleAddress(view, tab: tab, downloaded: false) } } }
        }
    }

    /// The page's content process ended. iPadOS ends pages nobody is looking at whenever it needs memory: that
    /// says nothing about the page, which sleeps until it is shown again. The page on screen loads again once;
    /// a second end within a minute shows an error instead of a loop.
    func contentProcessEnded(_ view: WKWebView, tab: UUID) {
        guard views[tab] === view else { return }
        resolvePrompts(of: tab)
        if let url = pageURL(tab), delegates[tab]?.hasDraft == true || pages[tab]?.error?.interruptedDraft == true {
            recoverOnReturn.remove(tab)
            pageErrors[tab] = BrowserPageError(kind: nil, url: url, detail: "", interruptedDraft: true)
            // Leave the delegate callback before detaching WebKit. A reload chosen meanwhile wins.
            Task { [weak self, weak view] in
                guard let self, let view, self.views[tab] === view, self.pages[tab]?.error?.interruptedDraft == true else { return }
                self.unloadView(tab, preserveHistory: true)
            }
            return
        }
        guard pageURL(tab) != nil, visibleTabs.contains(tab), view.window != nil else {
            // After WebKit is done with this call: the view goes away.
            Task { [weak self, weak view] in
                guard let self, let view, self.views[tab] === view else { return }
                if self.pageURL(tab) != nil, self.visibleTabs.contains(tab), view.window != nil {
                    self.contentProcessEnded(view, tab: tab); return
                }
                self.unloadView(tab, preserveHistory: true)
            }
            return
        }
        if UIApplication.shared.applicationState == .background { recoverOnReturn.insert(tab); return }
        let now = Self.now
        if (delegates[tab]?.lastCrash).map({ now - $0 > 60 }) ?? true {
            delegates[tab]?.lastCrash = now
            reload(tab)
        } else {
            pageErrors[tab] = BrowserPageError(kind: nil, url: pageURL(tab), detail: "", crashed: true)
        }
    }

    /// Back in the foreground: pages that ended meanwhile load again.
    func recoverEndedPages() {
        let ended = recoverOnReturn
        recoverOnReturn = []
        for tab in ended where views[tab] != nil { if visibleTabs.contains(tab) { reload(tab) } else { unloadView(tab, preserveHistory: true) } }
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
}
