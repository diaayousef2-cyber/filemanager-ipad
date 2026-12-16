import SwiftUI
import WebKit
import FileManagerCore

/// One per web view: WebKit's navigation, UI, script-message and download delegate, plus the page's
/// pull-to-refresh control and the gestures that focus the pane and collapse the bars.
@MainActor final class BrowserDelegate: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKDownloadDelegate, UIGestureRecognizerDelegate {
    weak var model: BrowserModel?
    let tab: UUID
    /// When the content process last ended (uptime), so a crash loop shows an error instead of reloading.
    var lastCrash: Double?
    private var paneGestures: [UIGestureRecognizer] = []
    private var pagingObservation: NSKeyValueObservation?
    private var lastTranslation = 0.0
    private var lastPageForward = 0.0
    private weak var historyPan: UIPanGestureRecognizer?
    private var historyDirection: CGFloat = 0
    private var historyItem: WKBackForwardListItem?
    private var historyPreview: UIView?
    private var historyTransition: Task<Void, Never>?
    private let historyImages: NSCache<WKBackForwardListItem, UIImage> = {
        let cache = NSCache<WKBackForwardListItem, UIImage>()
        cache.countLimit = 4
        cache.totalCostLimit = 12 * 1_048_576
        return cache
    }()
    private var edgeFeedback: UIVisualEffectView?
    private weak var view: WKWebView?
    private var refresh: UIRefreshControl?
    private var pullAllowed = true

    init(model: BrowserModel, tab: UUID) { self.model = model; self.tab = tab }

    // MARK: Scrolling and pull to refresh

    func attach(to view: WKWebView) {
        self.view = view
        view.scrollView.alwaysBounceVertical = true
        installRefresh()
        view.scrollView.panGestureRecognizer.addTarget(self, action: #selector(panned(_:)))
        pagingObservation = view.scrollView.observe(\.contentOffset, options: [.old, .new]) { [weak self] scroll, change in
            MainActor.assumeIsolated {
                if let old = change.oldValue, let new = change.newValue {
                    if (scroll.isDragging || scroll.isDecelerating), new.y > old.y { self?.pageForwardIfNeeded() }
                    if scroll.isDecelerating, new.y < old.y, new.y + scroll.adjustedContentInset.top <= 2 {
                        self?.settleChromeAtTop()
                    }
                }
            }
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(focusedPane))
        tap.cancelsTouchesInView = false
        let edge = UIPanGestureRecognizer(target: self, action: #selector(trackHistory(_:)))
        edge.maximumNumberOfTouches = 1
        historyPan = edge
        paneGestures = [tap, edge]
        view.scrollView.panGestureRecognizer.require(toFail: edge)
        for gesture in paneGestures {
            gesture.delegate = self
            view.addGestureRecognizer(gesture)
        }
    }

    func detach(from view: WKWebView) {
        pagingObservation?.invalidate()
        pagingObservation = nil
        view.scrollView.panGestureRecognizer.removeTarget(self, action: #selector(panned(_:)))
        for gesture in paneGestures { view.removeGestureRecognizer(gesture) }
        paneGestures.removeAll()
        historyPan = nil
        historyTransition?.cancel()
        historyTransition = nil
        historyPreview?.removeFromSuperview()
        historyPreview = nil
        historyImages.removeAllObjects()
        view.scrollView.transform = .identity
        edgeFeedback?.removeFromSuperview()
        edgeFeedback = nil
        self.view = nil
        if view.scrollView.refreshControl === refresh { view.scrollView.refreshControl = nil }
        refresh = nil
    }

    /// Off on pages that handle overscroll themselves (maps, editors, games).
    func setPullToRefresh(_ allowed: Bool) {
        guard allowed != pullAllowed else { return }
        pullAllowed = allowed
        if allowed { installRefresh() }
        else if let view, view.scrollView.refreshControl === refresh { view.scrollView.refreshControl = nil; refresh = nil }
    }

    private func installRefresh() {
        guard pullAllowed, let view, refresh == nil else { return }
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

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let scroll = view?.scrollView, let model else { return }
        let translation = -pan.translation(in: view).y
        switch pan.state {
        case .began:
            lastTranslation = translation
            model.focus(tab)
            model.beganScroll(tab, offset: scroll.contentOffset.y + scroll.adjustedContentInset.top)
        case .changed:
            let velocity = pan.velocity(in: view)
            let delta = translation - lastTranslation
            lastTranslation = translation
            guard abs(velocity.y) > abs(velocity.x) else { return }
            let inset = scroll.adjustedContentInset
            let offset = scroll.contentOffset.y + inset.top
            let viewport = scroll.bounds.height - inset.top - inset.bottom
            model.scrolled(tab, offset: offset, contentHeight: scroll.contentSize.height,
                           viewportHeight: viewport, delta: delta, velocity: -velocity.y, time: CACurrentMediaTime())
            if delta > 0 { pageForwardIfNeeded(speed: -velocity.y) }
        case .ended, .cancelled, .failed:
            withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .spring(response: 0.31, dampingFraction: 0.88)) {
                model.endedScroll(tab, cancelled: pan.state != .ended)
                if pan.state == .ended, pan.velocity(in: view).y >= 0,
                   scroll.contentOffset.y + scroll.adjustedContentInset.top <= 2 { settleChromeAtTop() }
            }
            if pan.state == .ended { pageForwardIfNeeded() }
        default: break
        }
    }

    private func settleChromeAtTop() {
        guard let model, tab == model.selectedTab, model.barVisibility < 1 else { return }
        withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .spring(response: 0.28, dampingFraction: 0.88)) {
            model.resetBars()
        }
    }

    private func pageForwardIfNeeded(speed: CGFloat = 0, documentNearEnd: Bool = false) {
        guard let model, model.selectedTab == tab, model.preferences.infinitePaging,
              let view, view.window != nil, model.readerArticles[tab] == nil, model.pageErrors[tab] == nil,
              model.blockedPages[tab] == nil else { return }
        let scroll = view.scrollView
        let viewport = scroll.bounds.height
        let remaining = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y - viewport
        let now = CACurrentMediaTime()
        let lead = max(480, viewport * 1.5, min(viewport * 3, speed * 0.85))
        guard viewport > 0, documentNearEnd || remaining <= lead, now - lastPageForward >= 0.32 else { return }
        lastPageForward = now
        view.callAsyncJavaScript("return (await globalThis.fmNextPage?.()) ?? false", arguments: [:], in: nil,
                                 in: BrowserPagination.world, completionHandler: nil)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = historyPan, gestureRecognizer === pan, let view else { return true }
        let velocity = pan.velocity(in: view)
        let start = pan.location(in: view).x - pan.translation(in: view).x
        guard abs(velocity.x) > max(30, abs(velocity.y) * 1.35) else { return false }
        if start <= 28, velocity.x > 0 { historyDirection = 1 }
        else if start >= view.bounds.width - 28, velocity.x < 0 { historyDirection = -1 }
        else { return false }
        guard historyTransition == nil else { return false }
        historyItem = historyDirection > 0 ? view.backForwardList.backItem : view.backForwardList.forwardItem
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer !== historyPan || otherGestureRecognizer !== view?.scrollView.panGestureRecognizer
    }

    private func rememberHistoryPage(_ web: WKWebView) {
        guard let item = web.backForwardList.currentItem, web.window != nil,
              web.bounds.width > 0, web.bounds.height > 0 else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = NSNumber(value: Double(min(680, web.bounds.width)))
        web.takeSnapshot(with: configuration) { [weak self, weak web] image, _ in
            guard let self, let web, self.view === web, web.backForwardList.currentItem === item,
                  let image, let pixel = image.cgImage else { return }
            self.historyImages.setObject(image, forKey: item, cost: pixel.bytesPerRow * pixel.height)
        }
    }

    private func makeHistoryPreview(_ item: WKBackForwardListItem, frame: CGRect) -> UIView {
        let preview = UIImageView(image: historyImages.object(forKey: item))
        preview.frame = frame
        preview.backgroundColor = .systemBackground
        preview.contentMode = .scaleAspectFill
        preview.clipsToBounds = true
        if preview.image == nil {
            let title = UILabel(frame: frame.insetBy(dx: 38, dy: 0).offsetBy(dx: -frame.minX, dy: -frame.minY))
            title.text = item.title ?? item.url.host
            title.textAlignment = .center
            title.textColor = .secondaryLabel
            title.font = .preferredFont(forTextStyle: .title2)
            title.numberOfLines = 2
            preview.addSubview(title)
        }
        preview.isUserInteractionEnabled = false
        preview.accessibilityElementsHidden = true
        return preview
    }

    @objc private func trackHistory(_ pan: UIPanGestureRecognizer) {
        guard let view else { return }
        let backward = historyDirection > 0
        let direction = historyDirection
        let distance = max(0, direction * pan.translation(in: view).x)
        let motion = !UIAccessibility.isReduceMotionEnabled
        let width = view.bounds.width
        switch pan.state {
        case .began:
            focusedPane()
            if let item = historyItem, motion {
                let preview = makeHistoryPreview(item, frame: view.bounds.offsetBy(dx: -direction * width, dy: 0))
                view.addSubview(preview)
                historyPreview = preview
            } else if historyItem == nil {
                showHistoryLimit(backward: backward, at: pan.location(in: view).y, in: view)
            }
        case .changed:
            if historyItem != nil, motion {
                let travel = direction * min(width, distance)
                view.scrollView.transform = CGAffineTransform(translationX: travel, y: 0)
                historyPreview?.transform = CGAffineTransform(translationX: travel, y: 0)
            } else if historyItem == nil {
                edgeFeedback?.alpha = min(1, distance / 44)
                if motion {
                    view.scrollView.transform = CGAffineTransform(translationX: direction * min(18, distance / 9), y: 0)
                }
            }
        case .ended, .cancelled, .failed:
            let item = historyItem
            historyItem = nil
            let committed = pan.state == .ended && distance >= width * 0.52
            if committed, let item {
                guard motion, let preview = historyPreview else { model?.go(to: item, in: tab); return }
                historyTransition = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1.2))
                    guard !Task.isCancelled else { return }
                    self?.finishHistoryTransition()
                }
                UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                    view.scrollView.transform = CGAffineTransform(translationX: direction * width, y: 0)
                    preview.transform = CGAffineTransform(translationX: direction * width, y: 0)
                } completion: { [weak self] _ in
                    guard let self, self.historyPreview === preview else { return }
                    self.model?.go(to: item, in: self.tab)
                }
                return
            }
            if item == nil, pan.state == .ended, distance > 35 {
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                UIAccessibility.post(notification: .announcement, argument: backward ? "No previous page" : "No next page")
            }
            let preview = historyPreview, badge = edgeFeedback
            historyPreview = nil; edgeFeedback = nil
            UIView.animate(withDuration: motion ? 0.32 : 0.12, delay: 0, usingSpringWithDamping: 0.90,
                           initialSpringVelocity: 0, options: [.beginFromCurrentState]) {
                view.scrollView.transform = .identity
                preview?.transform = .identity
                badge?.alpha = 0
            } completion: { _ in preview?.removeFromSuperview(); badge?.removeFromSuperview() }
        default: break
        }
    }

    private func showHistoryLimit(backward: Bool, at y: CGFloat, in view: WKWebView) {
        edgeFeedback?.removeFromSuperview()
        let badge = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
        badge.frame = CGRect(x: backward ? 12 : view.bounds.width - 56, y: max(12, min(y - 22, view.bounds.height - 56)), width: 44, height: 44)
        badge.layer.cornerRadius = 22
        badge.clipsToBounds = true
        badge.isUserInteractionEnabled = false
        let symbol = backward ? "chevron.left.to.line" : "chevron.right.to.line"
        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = .secondaryLabel
        icon.contentMode = .center
        icon.frame = badge.bounds
        badge.contentView.addSubview(icon)
        badge.alpha = 0
        view.addSubview(badge)
        edgeFeedback = badge
    }

    private func finishHistoryTransition() {
        guard let preview = historyPreview else { return }
        historyTransition?.cancel()
        historyTransition = nil
        historyPreview = nil
        view?.scrollView.transform = .identity
        UIView.animate(withDuration: 0.16) { preview.alpha = 0 } completion: { _ in preview.removeFromSuperview() }
    }

    // MARK: Messages

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        switch message.name {
        case "shield": model?.receiveShield(message, tab: tab)
        case "vaultStorage": model?.receiveVaultStorage(message, tab: tab)
        case "media": model?.receiveMedia(message, tab: tab)
        case "pagination":
            if message.frameInfo.isMainFrame, message.webView === view { pageForwardIfNeeded(documentNearEnd: true) }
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

    // MARK: Navigation

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { model?.committed(webView, tab: tab) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        refresh?.endRefreshing()
        finishHistoryTransition()
        model?.finished(webView, tab: tab)
        rememberHistoryPage(webView)
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { model?.started(webView, tab: tab) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        refresh?.endRefreshing()
        finishHistoryTransition()
        model?.loadFailed(error, in: webView, tab: tab, provisional: true)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        refresh?.endRefreshing()
        finishHistoryTransition()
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
            guard model.configureNavigation(webView, tab: tab, preferences: preferences, destination: url) else { return (.cancel, preferences) }
        } else if BrowserModel.allowed(url) {
            model.prepareShieldFrame(webView, tab: tab, url: url)
        }
        return (.allow, preferences)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        let kind = model?.addNavigationMedia(navigationResponse.response, in: webView, tab: tab)
        if navigationResponse.canShowMIMEType { decisionHandler(.allow) }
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
        guard let model, model.views[tab] === webView else { return nil }
        let link = elementInfo.linkURL.flatMap { BrowserModel.allowed($0) ? $0 : nil }
        // Links to other apps keep WebKit's own menu.
        if elementInfo.linkURL != nil, link == nil { return nil }
        let image = await PageTouch.image(in: webView)
        guard link != nil || image != nil else { return nil }
        let page = webView.url
        let tab = tab
        let incognito = model.incognitoSession(containing: tab)
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak model, weak webView] _ in
            MainActor.assumeIsolated {
                guard let model else { return UIMenu() }
                var sections: [UIMenuElement] = []
                if let link {
                    var open: [UIMenuElement] = [
                        UIAction(title: "Open in New Tab", image: UIImage(systemName: "plus.square.on.square")) { _ in model.openInNewTab(link, background: false) },
                        UIAction(title: "Open in Background", image: UIImage(systemName: "square.on.square.dashed")) { _ in model.openInNewTab(link, background: true) },
                    ]
                    if !incognito { open.append(UIAction(title: "Open in Incognito", image: UIImage(systemName: "eye.slash")) { _ in model.openIncognito(link) }) }
                    sections.append(UIMenu(options: .displayInline, children: open))
                    sections.append(UIMenu(options: .displayInline, children: [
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
        do {
            guard let model else { completionHandler(nil); return }
            guard response.expectedContentLength <= DownloadPolicy.maximum else { throw FMError.tooLarge }
            let filename = DownloadPolicy.filename(suggestedFilename, mime: response.mimeType)
            // nil: the download center took it over (WebKit's own transfer stops here).
            completionHandler(try model.prepareWebDownload(download, response: response, filename: filename))
        } catch { model?.error = error.localizedDescription; model?.finishWebDownload(download, error: error); completionHandler(nil) }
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
      addEventListener('touchstart', remember, {capture: true, passive: true});
      addEventListener('pointerdown', remember, {capture: true, passive: true});
      window.__fmTouch = {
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

    /// Resumes a continuation exactly once.
    @MainActor private final class Once<Value: Sendable> {
        var continuation: CheckedContinuation<Value, Never>?
        func finish(_ value: Value) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }
}
