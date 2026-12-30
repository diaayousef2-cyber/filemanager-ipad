import PDFKit
import SwiftUI
import WebKit
import FileManagerCore

// Tools for the page on screen: article check, pictures of pages, Reader, printing and opening links.

extension BrowserModel {
    // MARK: Page inspection (Reader, site icon, overscroll)

    /// One small script per finished page in its own content world: article check, icon address, and
    /// whether the page owns overscroll (then pull to refresh stays off).
    func inspectPage(_ view: WKWebView, tab: UUID, url: URL, privately: Bool) {
        let generation = documentGeneration[tab, default: 0]
        view.callAsyncJavaScript(ReaderScript.probe, arguments: [:], in: nil, in: ReaderScript.world) { [weak self, weak view] result in
            guard let self, let view, self.browsingAvailable, self.views[tab] === view, self.documentGeneration[tab, default: 0] == generation, view.url == url, case .success(let value) = result,
                  let info = value as? [String: Any] else { return }
            self.readerAvailable.set(info["reader"] as? Bool == true, tab)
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

    private nonisolated static func card(of picture: UIImage) async -> UIImage {
        let width = min(420, picture.size.width), scale = width / picture.size.width
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true; format.scale = 2
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: min(picture.size.height * scale, width * 0.75)), format: format).image { _ in
            picture.draw(in: CGRect(x: 0, y: 0, width: width, height: picture.size.height * scale))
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
        format.scale = min(max(1, view.traitCollection.displayScale * 0.75), 2_048 / max(size.width, size.height))
        let background = UIColor.systemBackground.resolvedColor(with: view.traitCollection)
        let large = UIGraphicsImageRenderer(size: size, format: format).image { context in
            background.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            view.drawHierarchy(in: CGRect(x: 0, y: -top, width: view.bounds.width, height: view.bounds.height), afterScreenUpdates: false)
        }
        snapshots.keep(large, for: id)
        // The card's small picture is made off the main thread: only the page itself has to be drawn here.
        let cards = snapshots
        Task { [weak self] in
            let small = await Self.card(of: large)
            guard let self, self.tab(id) != nil, cards.sharp(id) === large else { return }
            cards.store(small, large: large, for: id)
        }
        return large
    }

    // MARK: Opening and printing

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

    /// The article while Reader shows one, else the page.
    func printPage(_ id: UUID) {
        let article = readerArticles[id]
        guard let view = article == nil ? views[id] : page(id).reader, article != nil || views[id]?.url != nil else { return }
        let controller = UIPrintInteractionController()
        let info = UIPrintInfo.printInfo()
        info.jobName = article?.title ?? tab(id)?.title ?? "Web Page"
        info.outputType = .general
        controller.printInfo = info
        if let pdf = article?.pdf { controller.printingItem = pdf } else { controller.printFormatter = view.viewPrintFormatter() }
        Corners.makeWay(in: view.window)
        controller.present(from: CGRect(x: view.bounds.maxX - 60, y: 1, width: 1, height: 1), in: view, animated: true)
    }

    /// Find in what is read: the page, Reader's article or a saved page.
    func findOnPage(_ id: UUID? = nil) {
        let tab = id ?? selectedTab, page = page(tab)
        guard page.error == nil, page.blocked == nil, let view = page.article == nil ? views[tab] : page.reader else { return }
        let find: UIFindInteraction? = (view as? WKWebView)?.findInteraction ?? (view as? PDFView)?.findInteraction
        find?.presentFindNavigator(showingReplace: false)
    }

    @discardableResult func openInNewTab(_ url: URL, background: Bool) -> Bool {
        guard browsingAvailable, Self.allowed(url) else { return false }
        let opener = selectedTab
        let tab = BrowserTab(title: url.host ?? "New Tab", address: url.absoluteString, group: activeTab.group, opener: opener)
        guard insertTab(tab, after: opener, select: !background) else { return false }
        if background { loadAhead(tab.id) }
        return true
    }

    /// A bookmark opens in a tab of its own beside the open one, or in the new tab that is still empty.
    @discardableResult func openBookmark(_ url: URL) -> Bool {
        usesStartPage && readerArticles[selectedTab] == nil ? loadPage(url, byHand: true) : openInNewTab(url, background: false)
    }

    /// The page became shorter for the keyboard: what is typed in stays in sight, also where the page laid itself out anew.
    func revealField(_ tab: UUID) {
        let script = """
        let field = document.activeElement;
        while (field?.shadowRoot?.activeElement) field = field.shadowRoot.activeElement;
        if (!field || !(field.isContentEditable || /^(?:input|textarea|select)$/.test(field.localName))) return;
        const view = window.visualViewport, bottom = view ? view.offsetTop + view.height : innerHeight;
        const whole = field.getBoundingClientRect(), small = whole.height < bottom / 2;
        if (small) { if (whole.bottom > bottom - 4 || whole.top < 0) field.scrollIntoView({block: 'center'}); return; }
        const chosen = getSelection(), caret = chosen?.rangeCount ? chosen.getRangeAt(0).getBoundingClientRect() : null;
        if (caret?.height && caret.bottom > bottom - 4) scrollBy(0, caret.bottom - bottom + 40);
        """
        views[tab]?.callAsyncJavaScript(script, arguments: [:], in: nil, in: BrowserPagination.world, completionHandler: nil)
    }

    func downloadLinked(_ url: URL, page: URL?, tab: UUID) {
        guard Self.allowed(url), tabLocation(tab) != nil else { return }
        if BrowserMediaKind.from(url: url).isManifest { chooseStream(url, page: page, title: self.tab(tab)?.title, tab: tab, record: false); return }
        startDownload(url, page: page, tab: tab, webFallback: true, ask: true)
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

    func closeReader(_ tab: UUID? = nil) {
        let id = tab ?? selectedTab
        if readerArticles[id]?.saved != nil { nameSavedTab(id, "New Tab") }
        readerArticles[id] = nil
    }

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
}
