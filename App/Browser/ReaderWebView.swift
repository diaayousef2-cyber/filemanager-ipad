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
        init(model: BrowserModel, tab: UUID) { self.model = model; self.tab = tab }

        /// Links leave Reader and open in the tab (with ⌘ or a middle click, in a new tab).
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
            guard action.navigationType == .linkActivated, let url = action.request.url else {
                return (action.request.url?.absoluteString == "about:blank" || action.navigationType == .other ? .allow : .cancel, preferences)
            }
            if BrowserModel.allowed(url), let model {
                if action.modifierFlags.contains(.command) { model.openInNewTab(url, background: true) }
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
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.isFindInteractionEnabled = true
        view.isOpaque = false
        view.backgroundColor = .clear
        surface.view = view
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.tab = tab
        if coordinator.article != article.id {
            coordinator.article = article.id
            coordinator.style = style
            view.loadHTMLString(article.page(style: style), baseURL: article.url)
        } else if coordinator.style != style {
            coordinator.style = style
            // Restyle in place (the app's own world; page scripts stay off), keeping the reading position.
            view.callAsyncJavaScript("let s = document.querySelector('style'); if (s) s.textContent = css;", arguments: ["css": ReaderArticle.css(style)],
                                     in: nil, in: .defaultClient, completionHandler: nil)
        }
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.navigationDelegate = nil
    }
}
