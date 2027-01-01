import FileManagerCore
import PDFKit
import QuickLook
import SwiftUI
import WebKit

/// A PDF with the system's text selection, links and search.
struct PDFReader: View {
    let document: PDFDocument
    let pictures: PDFPagePictures
    let contents: [PDFChapter]
    /// Counts the requests to search.
    let finding: Int
    @State private var page = 1
    var body: some View {
        PDFPages(document: document, finding: finding, page: $page)
            .ignoresSafeArea(.container, edges: .horizontal)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if document.pageCount > 1 {
                    PageBar(page: $page, count: document.pageCount) {
                        PDFPagesButton(pictures: pictures, count: document.pageCount, page: $page)
                        PDFContentsButton(contents: contents, page: $page)
                    }
                }
            }
    }
}

private struct PDFPages: UIViewRepresentable {
    let document: PDFDocument
    let finding: Int
    @Binding var page: Int
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true; view.displayMode = .singlePageContinuous; view.backgroundColor = .clear
        view.isFindInteractionEnabled = true
        view.document = document
        context.coordinator.watch(view)
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if view.document !== document { view.document = document }
        if coordinator.shown != page, let target = document.page(at: page - 1) { coordinator.shown = page; view.go(to: target) }
        if coordinator.found != finding { coordinator.found = finding; view.findInteraction.presentFindNavigator(showingReplace: false) }
    }
    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) { coordinator.stop(); view.document = nil }

    @MainActor final class Coordinator {
        var parent: PDFPages, shown = 1, found: Int
        private var observer: NSObjectProtocol?
        init(_ parent: PDFPages) { self.parent = parent; found = parent.finding }
        func watch(_ view: PDFView) {
            observer = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self, weak view] _ in
                MainActor.assumeIsolated {
                    guard let self, let view, let page = view.currentPage, let index = view.document?.index(for: page), index != NSNotFound, index + 1 != self.shown else { return }
                    self.shown = index + 1
                    self.parent.page = index + 1
                }
            }
        }
        func stop() { if let observer { NotificationCenter.default.removeObserver(observer) }; observer = nil }
    }
}

/// The page, with steps and a jump, and room for one more tool. Below every PDF.
struct PageBar<Extra: View>: View {
    @Binding var page: Int
    let count: Int
    @ViewBuilder let extra: Extra
    @State private var jumping = false
    @State private var input = ""
    var body: some View {
        ViewThatFits(in: .horizontal) {
            FloatingBar { navigation; extra }.fixedSize(horizontal: true, vertical: false)
            // Split View, a long page count or large text: tools wrap instead of squeezing tap targets.
            VStack(spacing: Design.Space.xs) {
                FloatingBar { navigation }
                if Extra.self != EmptyView.self { FloatingBar { extra } }
            }
        }
        .padding(.horizontal, Design.Space.s)
        .padding(.vertical, Design.Space.s)
        .frame(maxWidth: .infinity)
        .alert("Go to Page", isPresented: $jumping) {
            let chosen = PDFPageLayout.validPage(input, count: count)
            TextField("1–\(count)", text: $input).keyboardType(.numberPad)
            Button("Go") { if let chosen { page = chosen } }.disabled(chosen == nil)
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder private var navigation: some View {
        IconButton("Previous Page", symbol: "chevron.backward") { page -= 1 }.disabled(page <= 1)
        Button { input = String(page); jumping = true } label: {
            RollingText("Page \(page) of \(count)", value: Double(page)).font(.callout.weight(.semibold)).lineLimit(1)
                .padding(.horizontal, Design.Space.s).frame(minHeight: Design.Size.touch).contentShape(Rectangle())
        }
        .buttonStyle(.press).accessibilityHint("Goes to a page you choose.").accessibilityIdentifier("pdf.page")
        IconButton("Next Page", symbol: "chevron.forward") { page += 1 }.disabled(page >= count)
    }
}

/// Opens the document's own table of contents. Not there when it has none.
struct PDFContentsButton: View {
    let contents: [PDFChapter]
    @Binding var page: Int
    @State private var shown = false
    var body: some View {
        if !contents.isEmpty {
            IconButton("Contents", symbol: "list.bullet.indent") { shown = true }.accessibilityIdentifier("pdf.contents")
                .popover(isPresented: $shown) { PDFContentsPanel(contents: contents, page: $page, shown: $shown) }
        }
    }
}
private struct PDFContentsPanel: View {
    let contents: [PDFChapter]
    @Binding var page: Int
    @Binding var shown: Bool
    var body: some View {
        // The chapter that is being read.
        let here = contents.lastIndex { $0.page <= page }
        PanelSheet("Contents", size: .popover, close: .none) {
            ScrollViewReader { reader in
                CardList {
                    ForEach(contents.indices, id: \.self) { index in
                        let chapter = contents[index]
                        Button { page = chapter.page; shown = false } label: {
                            HStack(spacing: Design.Space.s) {
                                Text(chapter.title).fontWeight(index == here ? .semibold : .regular).foregroundStyle(index == here ? Design.accent : Color.primary).lineLimit(2)
                                Spacer(minLength: Design.Space.s)
                                Text(chapter.page.formatted()).font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                            }
                            .padding(.leading, CGFloat(min(chapter.depth, 6)) * Design.Space.l).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(index == here ? .isSelected : [])
                    }
                }
                .onAppear { if let here { reader.scrollTo(here, anchor: .center) } }
            }
        }
    }
}

struct QuickLookView: UIViewControllerRepresentable {
    let url: URL
    func makeCoordinator() -> Coordinator { Coordinator(url) }
    func makeUIViewController(context: Context) -> QLPreviewController { let view = QLPreviewController(); view.dataSource = context.coordinator; return view }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(_ url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

/// A saved web page without its scripts and without the network.
struct OfflineHTML: UIViewRepresentable {
    let page: String
    /// Decode and prefix the document off the UI thread; WebKit itself must be created on it.
    nonisolated static func prepare(_ data: Data) throws -> String {
        guard let decoded = TextDraft.decode(data) else { throw FMError.unsupported("This saved page’s text encoding could not be read.") }
        return "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src data:; style-src 'unsafe-inline'; font-src data:;\">" + decoded.text
    }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration(); config.websiteDataStore = .nonPersistent(); config.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.isFindInteractionEnabled = true
        // Also keeps out remote pictures that would tell someone the page was opened.
        view.loadHTMLString(page, baseURL: nil)
        return view
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func updateUIView(_ view: WKWebView, context: Context) {}
    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            decisionHandler(navigationAction.request.url?.scheme == "about" ? .allow : .cancel)
        }
    }
}
