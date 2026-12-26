import SwiftUI
import WebKit
import FileManagerCore

/// Holds the reader's web view for saving as PDF.
@MainActor final class ReaderSurface {
    weak var view: WKWebView?
}

struct ReaderWebView: UIViewRepresentable {
    let model: BrowserModel
    let tab: UUID
    let article: ReaderArticle
    let style: ReaderStyle
    let surface: ReaderSurface

    final class Coordinator: NSObject, WKNavigationDelegate {
        weak var model: BrowserModel?
        var tab: UUID
        var article: UUID?
        var style: ReaderStyle?
        var start = 0.0
        var saved = false
        /// The article stands at its place: only from then on where it is scrolled means something.
        var ready = false
        init(model: BrowserModel, tab: UUID) { self.model = model; self.tab = tab }

        /// A saved article opens where reading stopped, once its pictures have their places.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard saved, !ready else { return }
            guard start > 0.01 else { ready = true; return }
            let part = start
            webView.callAsyncJavaScript("scrollTo(0, part * Math.max(0, document.documentElement.scrollHeight - innerHeight));", arguments: ["part": part], in: nil, in: .defaultClient) { [weak self] _ in self?.ready = true }
        }

        /// Links leave Reader and open in the tab (with ⌘ or a middle click, in a new tab).
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
            guard action.navigationType == .linkActivated, let url = action.request.url else {
                return (action.request.url?.absoluteString == "about:blank" || action.navigationType == .other ? .allow : .cancel, preferences)
            }
            if BrowserModel.allowed(url), let model {
                if action.modifierFlags.contains(.command) { model.openInNewTab(url, background: true) }
                else if saved { model.openInNewTab(url, background: false) }
                else { model.closeReader(tab); model.loadPage(url, in: tab) }
            }
            return (.cancel, preferences)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model, tab: tab) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.dataDetectorTypes = []
        if let saved = article.saved { configuration.setURLSchemeHandler(SavedPictures(list: model.reading, entry: saved), forURLScheme: SavedPictures.scheme) }
        let view = WKWebView(frame: .zero, configuration: configuration)
        if let saved = article.saved {
            let coordinator = context.coordinator
            coordinator.start = model.reading.place(of: article); coordinator.saved = true
            model.reading.opened(saved, in: article.id) { [weak view, weak coordinator] in coordinator?.ready == true ? view?.scrollView.readingPosition : nil }
        }
        view.navigationDelegate = context.coordinator
        view.isFindInteractionEnabled = true
        view.isOpaque = false
        view.backgroundColor = .clear
        surface.view = view
        model.page(tab).reader = view
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.tab = tab
        if coordinator.article != article.id {
            coordinator.article = article.id
            coordinator.style = style
            view.loadHTMLString(article.page(style: style), baseURL: article.saved == nil ? article.url : nil)
        } else if coordinator.style != style {
            coordinator.style = style
            // Restyle in place (the app's own world; page scripts stay off), keeping the reading position.
            view.callAsyncJavaScript("let s = document.querySelector('style'); if (s) s.textContent = css;", arguments: ["css": ReaderArticle.css(style)],
                                     in: nil, in: .defaultClient, completionHandler: nil)
        }
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        if coordinator.saved, let article = coordinator.article { coordinator.model?.reading.left(article) }
        view.stopLoading()
        view.navigationDelegate = nil
    }
}
