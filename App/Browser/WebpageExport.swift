import WebKit
import FileManagerCore

enum WebpageFormat: String, CaseIterable {
    case pdf = "PDF", html = "HTML", archive = "Web archive"
    var ext: String { switch self { case .pdf: return "pdf"; case .html: return "html"; case .archive: return "webarchive" } }
}

extension BrowserModel {
    /// A file name from a page title: no control characters or separators, at most 180 bytes.
    static func pageFilename(_ title: String, ext: String) -> String {
        let safeTitle = title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !"/\\:".unicodeScalars.contains($0) }.map(String.init).joined()
        var clipped = ""
        for character in safeTitle { if clipped.utf8.count + String(character).utf8.count > 180 { break }; clipped.append(character) }
        let name = clipped.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return (name.isEmpty ? "Webpage" : name) + "." + ext
    }

    func savePage(_ format: WebpageFormat) {
        guard browsingAvailable else { return }
        let tab = selectedTab, view = currentView
        guard let source = view.url, Self.allowed(source), !view.isLoading else { error = "Wait for an HTTP or HTTPS page to finish loading."; return }
        let filename = Self.pageFilename(view.title ?? source.host ?? "Webpage", ext: format.ext)
        saveCapture(filename, tab: tab, source: source) {
            let data: Data
            switch format {
            case .pdf:
                data = try await Self.pagePDF(view)
            case .html:
                guard let html = try await view.callAsyncJavaScript(Self.htmlSnapshot, arguments: [:], in: nil, contentWorld: .defaultClient) as? String else { throw FMError.invalidData }
                data = Data(html.utf8)
            case .archive:
                data = try await withCheckedThrowingContinuation { continuation in
                    view.createWebArchiveData { continuation.resume(with: $0) }
                }
            }
            guard view.url == source else { throw FMError.unsupported("The page changed during capture. Save it again.") }
            return data
        }
    }

    /// The whole page, also what lies outside of the screen.
    static func pagePDF(_ view: WKWebView) async throws -> Data {
        let size = view.scrollView.contentSize
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0, size.width <= 20_000, size.height <= 200_000 else { throw FMError.tooLarge }
        let configuration = WKPDFConfiguration(); configuration.rect = CGRect(origin: .zero, size: size)
        return try await view.pdf(configuration: configuration)
    }

    /// Saves a Reader article as a clean PDF (from the reader view) or a self-contained HTML page.
    func saveReader(_ article: ReaderArticle, tab: UUID, format: WebpageFormat, view: WKWebView?) {
        if article.saved != nil { exportSaved(article, format: format, view: view); return }
        let filename = Self.pageFilename(article.title.isEmpty ? (article.url.host ?? "Article") : article.title, ext: format == .pdf ? "pdf" : "html")
        let style = preferences.reader
        saveCapture(filename, tab: tab, source: article.url, article: article.id) {
            if format == .pdf {
                guard let view else { throw FMError.invalidData }
                return try await view.pdf(configuration: WKPDFConfiguration())
            }
            return Data(article.page(style: style).utf8)
        }
    }

    /// Captures the page and saves it like a finished download (in the private library when this
    /// is its browser).
    @discardableResult
    func saveCapture(_ filename: String, tab: UUID, source: URL, article: UUID? = nil,
                     capture: @escaping @MainActor () async throws -> Data) -> Task<Void, Never>? {
        guard let owner = documentStamp(for: tab), let downloads, let view = views[tab], view.url == source,
              !privateLibrary || vaultSession != nil, article == nil || readerArticles[tab]?.id == article else { return nil }
        guard pageExports[tab] == nil, pageExports.count < 2 else {
            error = "Finish the current page export before starting another."; return nil
        }
        let session = vaultSession, privately = privateLibrary
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            @MainActor
            func current() -> Bool {
                guard !Task.isCancelled, let self else { return false }
                return self.holds(owner) && (article == nil || self.readerArticles[tab]?.id == article)
            }
            defer {
                // Navigation/cancellation can start a replacement. Do not remove its registry entry.
                if self?.pageExports[tab]?.id == id { self?.pageExports[tab] = nil }
            }
            do {
                guard current() else { return }
                let data = try await capture()
                guard current() else { return }
                guard !data.isEmpty, data.count <= 128 * 1_048_576 else { throw FMError.tooLarge }
                try await downloads.saveGenerated(data, name: filename, privately: privately, session: session)
            } catch {
                if current() { self?.error = error.localizedDescription }
            }
        }
        pageExports[tab] = (id, task)
        return task
    }

    private static let htmlSnapshot = #"""
    if (document.documentElement.outerHTML.length > 16 * 1024 * 1024) throw new Error('Page is too large');
    const clone = document.documentElement.cloneNode(true);
    clone.querySelectorAll('script,iframe,object,embed,base').forEach(e => e.remove());
    clone.querySelectorAll('*').forEach(e => {
      for (const a of [...e.attributes]) if (/^on/i.test(a.name)) e.removeAttribute(a.name);
      if (e.matches('input[type="password"]')) e.removeAttribute('value');
      for (const a of ['src','href','poster']) if (e.hasAttribute(a)) {
        try { e.setAttribute(a, new URL(e.getAttribute(a), document.baseURI).href); } catch (_) {}
      }
    });
    const base = document.createElement('base'); base.href = document.baseURI;
    (clone.querySelector('head') || clone).prepend(base);
    return '<!doctype html>\n' + clone.outerHTML;
    """#
}
