import SwiftUI
import WebKit
import FileManagerCore

// What pages ask: JavaScript dialogs, sign-in, permissions and links to other apps. Memory only, except the
// website permissions the person chooses to remember (saved with the website settings).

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
        guard !prompt.answered, var list = prompts[prompt.tab], let index = list.firstIndex(where: { $0 === prompt }) else { return }
        list.remove(at: index)
        prompts[prompt.tab] = list.isEmpty ? nil : list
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
        guard let stamp = documentStamp(for: tab) else { return .deny }
        let pageSite = siteKey(for: view.url)
        let answer = await ask(.permission(kinds), tab: tab, origin: origin.host, embedded: pageSite != key)
        guard holds(stamp), views[tab] === view else { return .deny }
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
            guard let stamp = documentStamp(for: tab) else { return }
            let host = Self.sourceFrame(action)?.securityOrigin.host ?? view.url?.host ?? "This page"
            enqueue(BrowserPrompt(tab: tab, kind: .openApp(url, app), origin: host, handler: { [weak self] answer in
                guard answer.accepted, self?.holds(stamp) == true, self?.visibleTabs.contains(tab) == true else { return }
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
}
