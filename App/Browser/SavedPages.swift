import PDFKit
import SwiftUI
import WebKit
import FileManagerCore

/// Hands a saved article its pictures, each when it is needed: from the reading list's folder, or unsealed in memory
/// from the private library. A saved page can load nothing else.
@MainActor final class SavedPictures: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "fm-saved"
    nonisolated static func address(_ entry: UUID, _ number: Int) -> String { scheme + "://" + entry.uuidString.lowercased() + "/" + String(number) }

    private let list: ReadingList, entry: UUID
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]
    init(list: ReadingList, entry: UUID) { self.list = list; self.entry = entry }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.host?.lowercased() == entry.uuidString.lowercased(), let number = Int(url.lastPathComponent),
              let types = list.shelf[entry]?.pictures, types.indices.contains(number) else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
        let key = ObjectIdentifier(task), list = list, entry = entry
        running[key] = Task { [weak self] in
            let data = try? await list.file(entry, ReadingPacket.pictureFile(number))
            // WebKit raises an exception for an answer to a task it has stopped.
            guard let self, self.running.removeValue(forKey: key) != nil else { return }
            guard let data else { task.didFailWithError(URLError(.cannotOpenFile)); return }
            task.didReceive(URLResponse(url: url, mimeType: types[number], expectedContentLength: data.count, textEncodingName: nil))
            task.didReceive(data)
            task.didFinish()
        }
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { running.removeValue(forKey: ObjectIdentifier(task))?.cancel() }
}

/// A page that was kept whole, as PDF. It opens where reading stopped; its links open in tabs of their own.
struct SavedPDF: UIViewRepresentable {
    let model: BrowserModel
    let tab: UUID
    let article: ReaderArticle

    @MainActor final class Coordinator: NSObject, PDFViewDelegate {
        let model: BrowserModel, article: UUID
        /// The page has its size: only from then on its place means something.
        var ready = false
        init(model: BrowserModel, article: UUID) { self.model = model; self.article = article }
        func pdfViewWillClick(onLink sender: PDFView, with url: URL) { model.openInNewTab(url, background: false) }
    }
    func makeCoordinator() -> Coordinator { Coordinator(model: model, article: article.id) }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true; view.displayMode = .singlePageContinuous; view.backgroundColor = .clear
        view.isFindInteractionEnabled = true
        view.delegate = context.coordinator
        model.page(tab).reader = view
        if let pdf = article.pdf { view.document = PDFDocument(data: pdf) }
        let coordinator = context.coordinator, start = model.reading.place(of: article)
        if let saved = article.saved { model.reading.opened(saved, in: article.id) { [weak view, weak coordinator] in coordinator?.ready == true ? view.flatMap(Self.scroll)?.readingPosition : nil } }
        Task { [weak view] in
            try? await Task.sleep(for: .milliseconds(120))
            if start > 0.01, let view, let scroll = Self.scroll(view) { scroll.readingPosition = start }
            coordinator.ready = true
        }
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {}
    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        coordinator.model.reading.left(coordinator.article)
        view.delegate = nil; view.document = nil
    }
    static func scroll(_ view: PDFView) -> UIScrollView? { view.subviews.lazy.compactMap { $0 as? UIScrollView }.first }
}

extension UIScrollView {
    /// How far down the content is scrolled, 0…1; nil while there is nothing to measure. What fits on the screen is read.
    var readingPosition: Double? {
        get {
            guard contentSize.height > 1, bounds.height > 1 else { return nil }
            let room = contentSize.height - bounds.height + adjustedContentInset.top + adjustedContentInset.bottom
            return room < 8 ? 1 : Double(min(1, max(0, (contentOffset.y + adjustedContentInset.top) / room)))
        }
        set {
            guard let newValue else { return }
            let room = contentSize.height - bounds.height + adjustedContentInset.top + adjustedContentInset.bottom
            if room > 8 { contentOffset.y = room * newValue - adjustedContentInset.top }
        }
    }
}

extension BrowserModel {
    /// The reading list of this browser: the public one's own files, or the open library's.
    var reading: ReadingList {
        if let lead { return lead.reading }
        if let readingList { return readingList }
        let store: any ReadingStore
        if let vault, let vaultSession { store = VaultReadingStore(vault: vault, session: vaultSession) }
        else { store = PublicReadingStore(root: sessionsURL.deletingLastPathComponent().appendingPathComponent(sessionsURL.deletingPathExtension().lastPathComponent + " Reading List", isDirectory: true)) }
        let list = ReadingList(model: self, store: store)
        readingList = list
        return list
    }

    // MARK: Adding

    func addToReadingList(tab id: UUID) {
        guard let url = pageURL(id), let (session, index) = tabLocation(id) else { return }
        let source = documentStamp(for: selectedTab)
        reading.add(url, title: sessions[session].tabs[index].title, tab: id, session: sessions[session].id) { [weak self] in
            guard let self, let source, self.holds(source, selected: true) else { return }
            self.showBanner(source.tab, BrowserBanner(title: "Added to Reading List", symbol: "eyeglasses"))
        }
    }
    /// A link, a bookmark or a visited page: opened out of sight, unless a tab has it open.
    func addToReadingList(_ url: URL, title: String?) {
        guard Self.allowed(url) else { return }
        let source = documentStamp(for: selectedTab)
        reading.add(url, title: title ?? "", tab: tabs.first { views[$0.id]?.url == url }?.id, session: selectedSession) { [weak self] in
            guard let self, let source, self.holds(source, selected: true) else { return }
            Haptics.success()
            if !self.showsStartPage(source.tab) { self.showBanner(source.tab, BrowserBanner(title: "Added to Reading List", symbol: "eyeglasses")) }
        }
    }
    /// The first added stands first in the list.
    func addToReadingList(tabs ids: [UUID]) { for id in ids.reversed() { addToReadingList(tab: id) } }

    // MARK: Reading

    /// Opens a saved page in a tab of its own, or in the new tab that is open. Nothing is loaded.
    func readSaved(_ id: UUID) {
        guard let source = documentStamp(for: selectedTab), let entry = reading.shelf[id], entry.saved else { return }
        savedOpening?.task.cancel(); savedOpening = nil
        if let open = tabs.first(where: { readerArticles[$0.id]?.saved == id }) { selectTab(open.id); return }
        let request = UUID(), previous = pages[source.tab]?.article?.id, list = reading
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.savedOpening?.request == request { self.savedOpening = nil } }
            let wanted: @MainActor () -> Bool = {
                self.savedOpening?.request == request && self.holds(source, selected: true) && self.pages[source.tab]?.article?.id == previous
            }
            do {
                let (current, body, text) = try await list.document(id, stillWanted: wanted)
                guard wanted(), let url = URL(string: current.address) else { return }
                var tab = source.tab
                // Recheck after the two awaits: another window may have consumed the last tab slot.
                if !self.showsStartPage(tab) || self.readerArticles[tab] != nil {
                    guard self.hasRoom else { self.error = "This session has reached its \(Self.tabLimit)-tab limit."; return }
                    let new = BrowserTab(title: current.title, group: self.activeTab.group, opener: tab)
                    self.insertTab(new, after: tab); tab = new.id
                } else if self.admitPage(in: tab) { self.beginLife(tab) } else { return }
                self.readerArticles[tab] = ReaderArticle(current, url: url, body: body, text: text)
                self.nameSavedTab(tab, current.title)
                self.resetBars()
            } catch is CancellationError { return }
            catch { if wanted() { self.error = "“\(entry.title)” could not be opened. " + error.localizedDescription } }
        }
        savedOpening = (request, task)
    }
    func nameSavedTab(_ tab: UUID, _ title: String) {
        guard let (session, index) = tabLocation(tab), sessions[session].tabs[index].address == "about:blank", sessions[session].tabs[index].title != title else { return }
        sessions[session].tabs[index].title = title
    }

    /// The website itself, in the tab of the saved copy.
    func openOriginal(_ article: ReaderArticle, tab: UUID) { loadPage(article.url, in: tab) }

    /// A saved page as a file in Downloads (in the private library when this is its browser).
    func exportSaved(_ article: ReaderArticle, format: WebpageFormat, view: WKWebView?) {
        guard browsingAvailable, let downloads, let saved = article.saved, let entry = reading.shelf[saved] else { return }
        let style = preferences.reader, reading = reading, session = vaultSession, privately = privateLibrary
        Task { [weak self] in
            do {
                let data: Data, ext: String
                if let pdf = article.pdf { data = pdf; ext = "pdf" }
                else if format == .pdf { guard let view else { return }; data = try await view.pdf(configuration: WKPDFConfiguration()); ext = "pdf" }
                else {
                    var pictures: [String: String] = [:]
                    for (number, type) in entry.pictures.enumerated() {
                        if let bytes = try? await reading.file(saved, ReadingPacket.pictureFile(number)) { pictures[SavedPictures.address(saved, number)] = "data:" + type + ";base64," + bytes.base64EncodedString() }
                    }
                    let html = article.page(style: style), found = pictures
                    data = try await BackgroundWork.run { Data(ReadingPictures.replace(in: html) { found[$0] ?? ($0.hasPrefix("data:") ? $0 : nil) }.utf8) }
                    ext = "html"
                }
                guard let self, self.browsingAvailable else { return }
                try await downloads.saveGenerated(data, name: Self.pageFilename(article.title, ext: ext), privately: privately, session: session)
            } catch { if let self, self.browsingAvailable { self.error = error.localizedDescription } }
        }
    }
}
