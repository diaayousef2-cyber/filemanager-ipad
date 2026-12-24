import SwiftUI
import WebKit
import FileManagerCore

/// One per web view: WebKit's navigation, UI, script-message and download delegate, plus the page's
/// pull-to-refresh control and the gestures that focus the pane and collapse the bars.
@MainActor final class BrowserDelegate: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKDownloadDelegate, UIGestureRecognizerDelegate, UIScrollViewDelegate {
    weak var model: BrowserModel?
    let tab: UUID
    /// When the content process last ended (uptime), so a crash loop shows an error instead of reloading.
    var lastCrash: Double?
    private var paneGestures: [UIGestureRecognizer] = []
    private var loadingObservation: NSKeyValueObservation?
    private var progressObservations: [NSKeyValueObservation] = []
    /// WebKit's "this page makes sound" (a private property, observed only where it exists).
    private static let soundKey = "_isPlayingAudio"
    private var observesSound = false
    private var lastOffset: CGFloat = 0
    private var lastPageForward = 0.0
    /// The page reported being in its lower tenth (for the overlay button).
    private(set) var pageIsLow = false
    /// The scroll indicator was matched to this page's background.
    private var shaded = false
    private(set) var swipe: HistorySwipe?
    private weak var view: WKWebView?
    private var refresh: UIRefreshControl?
    /// Pull to refresh needs both: the page leaves overscroll to the browser, and the settings want it.
    private var pullAllowed = true
    private var pullWanted = true

    init(model: BrowserModel, tab: UUID) { self.model = model; self.tab = tab }

    // MARK: Scrolling and pull to refresh

    func attach(to view: WKWebView) {
        self.view = view
        view.scrollView.alwaysBounceVertical = true
        installRefresh()
        // WebKit keeps its own delegate and passes the same calls on to this one.
        view.scrollView.delegate = self
        let tap = UITapGestureRecognizer(target: self, action: #selector(focusedPane))
        tap.cancelsTouchesInView = false
        paneGestures = [tap]
        for gesture in paneGestures {
            gesture.delegate = self
            view.addGestureRecognizer(gesture)
        }
        let tab = tab
        let swipe = HistorySwipe(area: { [weak self] in self?.model?.preferences.swipeNavigation ?? .off },
                                 focus: { [weak self] in self?.focusedPane() },
                                 step: { [weak self] backward in self?.model?.step(tab, backward: backward) },
                                 preview: { [weak self] step in self?.model?.preview(step) ?? ("", nil) },
                                 take: { [weak self] step in self?.model?.take(step, in: tab) })
        swipe.attach(to: view)
        self.swipe = swipe
        loadingObservation = view.observe(\.isLoading, options: [.new]) { [weak self] web, _ in
            // After the current update: a view is often made, and starts loading, while SwiftUI draws.
            DispatchQueue.main.async { [weak self, weak web] in MainActor.assumeIsolated { if let web { self?.follow(web) } } }
        }
        progressObservations = [
            view.observe(\.estimatedProgress, options: [.new]) { [weak self] web, _ in MainActor.assumeIsolated { self?.followProgress(web) } },
            view.observe(\.canGoBack, options: [.new]) { [weak self] web, _ in DispatchQueue.main.async { [weak self, weak web] in MainActor.assumeIsolated { if let web { self?.follow(web) } } } },
            view.observe(\.canGoForward, options: [.new]) { [weak self] web, _ in DispatchQueue.main.async { [weak self, weak web] in MainActor.assumeIsolated { if let web { self?.follow(web) } } } },
        ]
        observesSound = view.responds(to: NSSelectorFromString(Self.soundKey))
        if observesSound { view.addObserver(self, forKeyPath: Self.soundKey, options: [.new], context: nil) }
        observeResources(of: view, true)
    }

    func detach(from view: WKWebView) {
        loadingObservation?.invalidate()
        loadingObservation = nil
        progressObservations = []
        if observesSound { view.removeObserver(self, forKeyPath: Self.soundKey); observesSound = false }
        view.scrollView.delegate = nil
        for gesture in paneGestures { view.removeGestureRecognizer(gesture) }
        paneGestures.removeAll()
        swipe?.detach()
        swipe = nil
        observeResources(of: view, false)
        referrers.removeAll()
        self.view = nil
        if view.scrollView.refreshControl === refresh { view.scrollView.refreshControl = nil }
        refresh = nil
    }

    /// The page's own state, for its tab and bar only.
    private func follow(_ web: WKWebView) {
        guard let model, self.view === web else { return }
        let page = model.page(tab)
        if page.loading != web.isLoading { page.loading = web.isLoading }
        if page.canGoBack != web.canGoBack { page.canGoBack = web.canGoBack }
        if page.canGoForward != web.canGoForward { page.canGoForward = web.canGoForward }
        if page.secure != web.hasOnlySecureContent { page.secure = web.hasOnlySecureContent }
        if !web.isLoading, page.progress != 1 { page.progress = 1 }
    }

    private func followProgress(_ web: WKWebView) {
        guard let model, self.view === web else { return }
        let page = model.page(tab), value = web.estimatedProgress
        // A step anyone can see: WebKit reports many smaller ones.
        if abs(value - page.progress) >= 0.01 || value >= 1 && page.progress != 1 { page.progress = value }
    }

    nonisolated override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        let sounding = (change?[.newKey] as? NSNumber)?.boolValue ?? false
        onMain { [weak self] in guard let self else { return }; self.model?.audibleTabs.set(sounding, self.tab) }
    }

    /// Off on pages that handle overscroll themselves (maps, editors, games).
    func setPullToRefresh(pageAllows: Bool) { pullAllowed = pageAllows; applyRefresh() }

    /// Off when the browser or this website is set not to.
    func setPullToRefresh(wanted: Bool) { pullWanted = wanted; applyRefresh() }

    private func applyRefresh() {
        if pullAllowed && pullWanted { installRefresh() }
        else if let refresh {
            refresh.endRefreshing()
            if let view, view.scrollView.refreshControl === refresh { view.scrollView.refreshControl = nil }
            self.refresh = nil
        }
    }

    private func installRefresh() {
        guard pullAllowed, pullWanted, let view, refresh == nil else { return }
        let control = UIRefreshControl()
        control.addTarget(self, action: #selector(pulled(_:)), for: .valueChanged)
        view.scrollView.refreshControl = control
        refresh = control
    }

    @objc private func pulled(_ control: UIRefreshControl) {
        model?.reload(tab)
        // The spinner gives way as soon as the reload starts; WebKit's progress line takes over.
        Task { [weak control] in
            try? await Task.sleep(for: .milliseconds(450))
            control?.endRefreshing()
        }
    }

    @objc private func focusedPane() { model?.focus(tab) }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        model?.focus(tab)
        // Late styles and pages that change their colors are caught when the page is first moved.
        if !shaded { shadeIndicator() }
    }

    /// The scroll indicator in the colour that stands out on this page: light on dark pages, dark on
    /// light ones, without the system's thin border that makes it faint on either.
    func shadeIndicator() {
        guard let view else { return }
        shaded = true
        view.callAsyncJavaScript(Self.pageShade, arguments: [:], in: nil, in: BrowserPagination.world) { [weak self, weak view] result in
            guard let self, let view, self.view === view else { return }
            let luminance = (try? result.get()) as? Double
            let dark = luminance.map { $0 < 0.5 } ?? (view.traitCollection.userInterfaceStyle == .dark)
            let style: UIScrollView.IndicatorStyle = dark ? .white : .black
            if view.scrollView.indicatorStyle != style { view.scrollView.indicatorStyle = style }
        }
    }

    /// 1 when what the page paints behind its content is light, 0 when dark, nil where it paints nothing.
    private static let pageShade = #"""
    for (const node of [document.body, document.documentElement]) {
      if (!node) continue;
      const parts = getComputedStyle(node).backgroundColor.match(/[\d.]+/g)?.map(Number);
      if (!parts || parts.length < 3 || (parts.length > 3 && parts[3] < 0.5)) continue;
      const [r, g, b] = parts.map(value => { const c = value / 255; return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4; });
      return 0.2126 * r + 0.7152 * g + 0.0722 * b > 0.18 ? 1 : 0;
    }
    return null;
    """#

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard let model else { return }
        let offset = scrollView.contentOffset.y, down = offset > lastOffset
        lastOffset = offset
        if followsBars { model.bars.moved(scrollView) }
        if down, scrollView.isDragging || scrollView.isDecelerating { pageForwardIfNeeded(speed: -scrollView.panGestureRecognizer.velocity(in: scrollView).y) }
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard followsBars, let model else { return }
        if let better = model.bars.released(velocity: velocity.y * 1_000, target: targetContentOffset.pointee.y) { targetContentOffset.pointee.y = better }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) { if !decelerate { rested(scrollView) } }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { rested(scrollView) }

    private func rested(_ scrollView: UIScrollView) { if followsBars { model?.bars.settle(scrollView) } }

    /// The focused page moves the bars, unless they are set to stay or Reader covers the page.
    private var followsBars: Bool {
        guard let model else { return false }
        return model.preferences.collapseBars && model.selectedTab == tab && model.readerArticles[tab] == nil
    }

    private func pageForwardIfNeeded(speed: CGFloat = 0, documentNearEnd: Bool = false) {
        guard let model, model.selectedTab == tab, let view, view.window != nil, model.readerArticles[tab] == nil,
              model.pageErrors[tab] == nil, model.blockedPages[tab] == nil else { return }
        let scroll = view.scrollView
        let viewport = scroll.bounds.height
        let remaining = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y - viewport
        let now = CACurrentMediaTime()
        let lead = max(480, viewport * 1.5, min(viewport * 3, speed * 0.85))
        guard viewport > 0, documentNearEnd || remaining <= lead, now - lastPageForward >= 0.32,
              let mode = model.options(for: tab)?.paging, mode != .off else { return }
        lastPageForward = now
        // In the overlay mode the page joins only after its button was pressed.
        view.callAsyncJavaScript("return (await globalThis.fmNextPage?.(consent)) ?? false", arguments: ["consent": mode == .overlay], in: nil,
                                 in: BrowserPagination.world, completionHandler: nil)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

    // MARK: Messages

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        switch message.name {
        case "shield": model?.receiveShield(message, tab: tab)
        case "vaultStorage": model?.receiveVaultStorage(message, tab: tab)
        case "media": model?.receiveMedia(message, tab: tab)
        case "translation": if message.webView === view { model?.receiveTranslation(message, tab: tab) }
        case "pagination":
            guard message.frameInfo.isMainFrame, message.webView === view else { return }
            if let report = message.body as? [String: Any], let lower = report["lower"] as? Bool {
                pageIsLow = lower
                model?.pagingLower(tab, lower)
            } else if let report = message.body as? [String: Any], let page = (report["joined"] as? NSNumber)?.intValue, let address = report["address"] as? String {
                model?.pagingJoined(tab, page: page, address: address)
            } else if let report = message.body as? [String: Any] {
                if report["ended"] as? Bool == true { model?.pagingEnded(tab) } else if report["failed"] as? Bool == true { model?.pagingFailed(tab) }
            } else { pageForwardIfNeeded(documentNearEnd: true) }
        default: break
        }
    }

    /// WebKit reports each load a content rule list acted on (a long-standing private delegate callback;
    /// read defensively, so a missing or changed callback only leaves the counter at zero).
    @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
    func shieldRuleList(_ webView: WKWebView?, identifier: NSString?, performedAction action: NSObject?, forURL url: NSURL?) {
        guard let webView, let action, action.responds(to: NSSelectorFromString("blockedLoad")),
              (action.value(forKey: "blockedLoad") as? Bool) == true else { return }
        model?.countBlockedRequest(webView, tab: tab, url: url as URL?)
    }

    /// WebKit's own report of each resource a page loads, with its request headers (a long-standing
    /// private delegate, read defensively): it also sees players that fetch from a worker.
    private var referrers: [UInt64: URL] = [:]

    private static func loadID(_ info: NSObject?) -> UInt64? {
        guard let info, info.responds(to: NSSelectorFromString("resourceLoadID")) else { return nil }
        return (info.value(forKey: "resourceLoadID") as? NSNumber)?.uint64Value
    }

    @objc(webView:resourceLoad:didSendRequest:)
    func pageRequested(_ webView: WKWebView?, resource: NSObject?, request: URLRequest?) {
        guard let id = Self.loadID(resource), let request, let value = request.value(forHTTPHeaderField: "Referer") ?? request.value(forHTTPHeaderField: "Origin"),
              value.utf8.count <= 4_096, let referrer = URL(string: value) else { return }
        if referrers.count >= 400 { referrers.removeAll(keepingCapacity: true) }
        referrers[id] = referrer
    }

    @objc(webView:resourceLoad:didReceiveResponse:)
    func pageReceived(_ webView: WKWebView?, resource: NSObject?, response: URLResponse?) {
        let referrer = Self.loadID(resource).flatMap { referrers.removeValue(forKey: $0) }
        guard let webView, let response else { return }
        model?.noteResource(response, referrer: referrer, in: webView, tab: tab)
    }

    private func observeResources(of view: WKWebView, _ observe: Bool) {
        let setter = NSSelectorFromString("_setResourceLoadDelegate:")
        if view.responds(to: setter) { view.perform(setter, with: observe ? self : nil) }
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        pageIsLow = false
        shaded = false
        swipe?.committed()
        model?.committed(webView, tab: tab)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        refresh?.endRefreshing()
        shadeIndicator()
        model?.finished(webView, tab: tab)
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { model?.started(webView, tab: tab) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        refresh?.endRefreshing()
        swipe?.loadEnded()
        model?.loadFailed(error, in: webView, tab: tab, provisional: true)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        refresh?.endRefreshing()
        swipe?.loadEnded()
        model?.loadFailed(error, in: webView, tab: tab, provisional: false)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { model?.contentProcessEnded(webView, tab: tab) }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        guard let url = navigationAction.request.url else { return (.cancel, preferences) }
        if BrowserModel.sameBlobOrigin(url, as: BrowserModel.sourceFrame(navigationAction)?.request.url) {
            if navigationAction.shouldPerformDownload { return (.download, preferences) }
            return (navigationAction.targetFrame?.isMainFrame == false ? .allow : .cancel, preferences)
        }
        guard let model, await model.readyWebsiteData(tab), model.views[tab] === webView else { return (.cancel, preferences) }
        let topLevel = navigationAction.targetFrame?.isMainFrame != false
        let kind = BrowserLinkKind.classify(url)
        switch kind {
        case .app, .intent:
            // Another app (mail, phone, App Store…): asked when tapped, stopped quietly otherwise (B-52, B-82).
            if topLevel { model.openExternal(url, kind: kind, action: navigationAction, in: webView, tab: tab) }
            return (.cancel, preferences)
        case .blocked:
            return (.cancel, preferences)
        case .web, .internalPage:
            break
        }
        let internalFrame = navigationAction.targetFrame?.isMainFrame == false && url.absoluteString == "about:srcdoc"
        guard BrowserModel.allowed(url) || url.absoluteString == "about:blank" || internalFrame else { return (.cancel, preferences) }
        if navigationAction.shouldPerformDownload { return (.download, preferences) }
        // A new window: the shield decides in createWebViewWith; this tab's own page is not changing.
        if navigationAction.targetFrame == nil { return (.allow, preferences) }
        if topLevel {
            switch navigationAction.navigationType {
            case .linkActivated, .formSubmitted, .formResubmitted, .backForward, .reload: model.userNavigations.insert(tab)
            default: break
            }
            if BrowserModel.allowed(url) {
                // Website settings need the public suffix list (loaded in the background at launch, milliseconds).
                if !model.shield.suffixesReady { await model.shield.waitForSuffixes(within: 1) }
                guard model.shieldAllowsNavigation(webView, tab: tab, action: navigationAction, destination: url) else { return (.cancel, preferences) }
                // While lists load at startup, wait briefly so the page is still filtered.
                if model.shieldWaitsForLists(tab: tab, url: url) { await model.shield.ready(within: 2) }
            }
            if let clean = model.withoutTracking(navigationAction, tab: tab, url: url) {
                model.continueNavigation(webView, tab: tab, action: navigationAction, at: clean)
                return (.cancel, preferences)
            }
            guard model.configureNavigation(webView, tab: tab, preferences: preferences, destination: url) else { return (.cancel, preferences) }
            swipe?.leaving()
        } else if BrowserModel.allowed(url) {
            model.prepareShieldFrame(webView, tab: tab, url: url)
        }
        return (.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        let kind = model?.addNavigationMedia(navigationResponse.response, in: webView, tab: tab)
        // The website says to save this, whatever kind it is.
        let attachment = (navigationResponse.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?
            .trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment") == true
        if attachment { decisionHandler(.download) }
        else if navigationResponse.canShowMIMEType { decisionHandler(.allow) }
        else { decisionHandler(kind?.isManifest == true ? .cancel : .download) }
    }

    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let model else { return (.performDefaultHandling, nil) }
        return await model.authenticate(challenge, in: webView, tab: tab)
    }

    // MARK: Windows

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard navigationAction.targetFrame == nil else { return nil }
        if let url = navigationAction.request.url {
            switch BrowserLinkKind.classify(url) {
            case .app, .intent:
                model?.openExternal(url, kind: BrowserLinkKind.classify(url), action: navigationAction, in: webView, tab: tab)
                return nil
            default: break
            }
        }
        return model?.openPopup(from: tab, configuration: configuration, action: navigationAction)
    }

    func webViewDidClose(_ webView: WKWebView) { model?.closePopup(tab) }

    // MARK: JavaScript dialogs (B-50)

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable () -> Void) {
        guard let model else { completionHandler(); return }
        model.runDialog(.alert(Self.bounded(message)), frame: frame, in: webView, tab: tab) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard let model else { completionHandler(false); return }
        model.runDialog(.confirm(Self.bounded(message)), frame: frame, in: webView, tab: tab) { completionHandler($0.accepted) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        guard let model else { completionHandler(nil); return }
        model.runDialog(.text(Self.bounded(prompt), defaultText: Self.bounded(defaultText ?? "")), frame: frame, in: webView, tab: tab) { answer in
            completionHandler(answer.accepted ? (answer.text ?? "") : nil)
        }
    }

    private static func bounded(_ text: String) -> String { String(text.prefix(2_000)) }

    // MARK: Permissions (B-61)

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
                 type: WKMediaCaptureType) async -> WKPermissionDecision {
        guard let model else { return .deny }
        let kinds: [BrowserPermissionKind] = switch type {
        case .camera: [.camera]
        case .microphone: [.microphone]
        case .cameraAndMicrophone: [.camera, .microphone]
        @unknown default: []
        }
        return await model.decidePermission(kinds, origin: origin, frame: frame, in: webView, tab: tab)
    }

    func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void) {
        guard let model else { decisionHandler(.deny); return }
        let tab = tab
        Task { @MainActor in decisionHandler(await model.decidePermission([.motion], origin: origin, frame: frame, in: webView, tab: tab)) }
    }

    // MARK: Link and image menu (B-54, F-72)

    func webView(_ webView: WKWebView, contextMenuConfigurationFor elementInfo: WKContextMenuElementInfo) async -> UIContextMenuConfiguration? {
        guard let model, model.browsingAvailable, model.views[tab] === webView else { return nil }
        let original = webView.url
        let link = elementInfo.linkURL.flatMap { BrowserModel.allowed($0) ? $0 : nil }
        // Links to other apps keep WebKit's own menu.
        if elementInfo.linkURL != nil, link == nil { return nil }
        let image = await PageTouch.image(in: webView)
        guard model.browsingAvailable, model.views[tab] === webView, webView.url == original, link != nil || image != nil else { return nil }
        let page = webView.url
        let tab = tab
        let incognito = model.incognitoSession(containing: tab)
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak model, weak webView] _ in
            MainActor.assumeIsolated {
                guard let model, model.browsingAvailable, model.views[tab] === webView else { return UIMenu() }
                var sections: [UIMenuElement] = []
                if let link {
                    var open: [UIMenuElement] = [
                        UIAction(title: "Open in New Tab", image: UIImage(systemName: "plus.square.on.square")) { _ in model.openInNewTab(link, background: false) },
                        UIAction(title: "Open in Background", image: UIImage(systemName: "square.on.square.dashed")) { _ in model.openInNewTab(link, background: true) },
                    ]
                    if !incognito { open.append(UIAction(title: "Open in Incognito", image: UIImage(systemName: "eye.slash")) { _ in model.openIncognito(link) }) }
                    sections.append(UIMenu(options: .displayInline, children: open))
                    sections.append(UIMenu(options: .displayInline, children: [
                        UIAction(title: "Add to Reading List", image: UIImage(systemName: "eyeglasses")) { _ in model.addToReadingList(link, title: nil) },
                        UIAction(title: "Download Linked File", image: UIImage(systemName: "arrow.down.circle")) { _ in model.downloadLinked(link, page: page, tab: tab) },
                        UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { _ in UIPasteboard.general.url = link },
                        UIAction(title: "Share Link…", image: UIImage(systemName: "square.and.arrow.up")) { _ in webView.map { Self.share([link], from: $0) } },
                    ]))
                }
                if let image {
                    var actions: [UIMenuElement] = []
                    if BrowserModel.allowed(image) {
                        actions.append(UIAction(title: "Open Image in New Tab", image: UIImage(systemName: "photo.on.rectangle")) { _ in model.openInNewTab(image, background: false) })
                        actions.append(UIAction(title: "Save Image to Downloads", image: UIImage(systemName: "square.and.arrow.down")) { _ in model.downloadLinked(image, page: page, tab: tab) })
                    }
                    actions.append(UIAction(title: "Save to Photos", image: UIImage(systemName: "photo.badge.plus")) { _ in model.saveImageToPhotos(image, tab: tab, page: page) })
                    actions.append(UIAction(title: "Copy Image", image: UIImage(systemName: "doc.on.doc")) { _ in model.copyImage(image, tab: tab, page: page) })
                    sections.append(UIMenu(title: "Image", options: .displayInline, children: actions))
                }
                return UIMenu(children: sections)
            }
        }
    }

    func webView(_ webView: WKWebView, contextMenuForElement elementInfo: WKContextMenuElementInfo, willCommitWithAnimator animator: UIContextMenuInteractionCommitAnimating) {
        guard let link = elementInfo.linkURL, BrowserModel.allowed(link), let model else { return }
        let tab = tab
        animator.addCompletion { MainActor.assumeIsolated { model.loadPage(link, in: tab) } }
    }

    static func share(_ items: [Any], from view: UIView) {
        guard var top = view.window?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.popoverPresentationController?.sourceView = view
        controller.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        top.present(controller, animated: true)
    }

    // MARK: Downloads

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { model?.adoptWebDownload(download, delegate: self) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { model?.adoptWebDownload(download, delegate: self) }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        Task { @MainActor [weak self] in
            guard let model = self?.model else { completionHandler(nil); return }
            do {
                guard response.expectedContentLength <= DownloadPolicy.maximum else { throw FMError.tooLarge }
                let filename = DownloadPolicy.filename(suggestedFilename, mime: response.mimeType)
                // nil: the download center took it over (WebKit's own transfer stops here).
                completionHandler(try await model.prepareWebDownload(download, response: response, filename: filename))
                if let tab = self?.tab { model.closeEmptyPopup(tab) }
            } catch { model.error = error.localizedDescription; model.finishWebDownload(download, error: error); completionHandler(nil) }
        }
    }
    func downloadDidFinish(_ download: WKDownload) { model?.finishWebDownload(download) }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) { model?.finishWebDownload(download, error: error) }
}

/// What the person last touched on a page (an isolated-world script), for the image menu.
enum PageTouch {
    @MainActor static let script = WKUserScript(source: #"""
    (() => {
      if (window.__fmTouch) return;
      let last = null;
      const remember = e => { last = e.target instanceof Element ? e.target : null; };
      // Fields the person typed in: a page with text not sent yet is not put to sleep.
      const typed = new Set();
      addEventListener('input', e => {
        const field = e.composedPath()[0];
        if (!e.isTrusted || !(field instanceof HTMLElement)) return;
        const text = field instanceof HTMLTextAreaElement || field instanceof HTMLInputElement && /^(?:text|email|tel|url|number|)$/.test(field.type) || field.isContentEditable;
        if (text && typed.size < 64) typed.add(new WeakRef(field));
      }, {capture: true, passive: true});
      addEventListener('submit', () => typed.clear(), true);
      addEventListener('touchstart', remember, {capture: true, passive: true});
      addEventListener('pointerdown', remember, {capture: true, passive: true});
      window.__fmTouch = {
        draft() {
          for (const ref of typed) { const field = ref.deref(); if (field?.isConnected && (field.value ?? field.textContent ?? '').trim().length > 2) return true; }
          return false;
        },
        image() {
          if (!last || !last.isConnected) return null;
          let node = last.closest('img, picture, video[poster]');
          if (!node) {
            const inner = last.querySelectorAll ? last.querySelectorAll('img') : [];
            if (inner.length === 1) node = inner[0];
          }
          if (node && node.tagName === 'PICTURE') node = node.querySelector('img');
          if (!node) return null;
          const src = node.tagName === 'VIDEO' ? node.poster : (node.currentSrc || node.src);
          if (!src || src.length > 8 * 1024 * 1024) return null;
          try { const u = new URL(src, document.baseURI); return /^(https?|data):$/.test(u.protocol) ? u.href : null; } catch (_) { return null; }
        }
      };
    })();
    """#, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: ReaderScript.world)

    /// The touched image's address, or nil within 400 ms (a busy page never holds up the menu).
    @MainActor static func image(in view: WKWebView) async -> URL? {
        let once = Once<URL?>()
        return await withCheckedContinuation { continuation in
            MainActor.assumeIsolated {
                once.continuation = continuation
                view.callAsyncJavaScript("return window.__fmTouch?.image() ?? null", arguments: [:], in: nil, in: ReaderScript.world) { result in
                    let text = (try? result.get()) as? String
                    once.finish(text.flatMap { URL(string: $0) }.flatMap { $0.scheme == "data" ? ($0.absoluteString.hasPrefix("data:image/") ? $0 : nil) : $0 })
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    once.finish(nil)
                }
            }
        }
    }

    /// Whether the page holds text the person typed and has not sent. No answer within 300 ms is no.
    @MainActor static func holdsDraft(_ view: WKWebView) async -> Bool {
        let once = Once<Bool>()
        return await withCheckedContinuation { continuation in
            MainActor.assumeIsolated {
                once.continuation = continuation
                view.callAsyncJavaScript("return window.__fmTouch?.draft() === true", arguments: [:], in: nil, in: ReaderScript.world) { result in
                    once.finish((try? result.get()) as? Bool == true)
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    once.finish(false)
                }
            }
        }
    }

    /// Resumes a continuation exactly once.
    @MainActor private final class Once<Value: Sendable> {
        var continuation: CheckedContinuation<Value, Never>?
        func finish(_ value: Value) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }
}
