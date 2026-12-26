import SwiftUI
import Translation
import FileManagerCore

/// Reader in place of a pane's page: the article in a script-free web view, its own quiet bar like the browser's,
/// and a line that shows how long it takes.
struct ReaderView: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let article: ReaderArticle
    @ObservedObject private var speech = ReaderSpeech.shared
    @State private var translating = false
    @State private var styling = false
    @State private var surface = ReaderSurface()

    private var reading: Bool { speech.speaking == article.id }

    var body: some View {
        VStack(spacing: 0) {
            bar
            if article.pdf != nil { SavedPDF(model: model, tab: tab, article: article) }
            else { ReaderWebView(model: model, tab: tab, article: article, style: model.preferences.reader, surface: surface) }
        }
        .background(ReaderPaper(theme: model.preferences.reader.theme).background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.view")
        .translationPresentation(isPresented: $translating, text: article.translationText)
        .onChange(of: article.id) { old, _ in speech.stop(article: old) }
        .onDisappear { speech.stop(article: article.id); if article.saved != nil { model.reading.left(article.id) } }
    }

    private var bar: some View {
        HStack(spacing: 0) {
            IconButton(article.saved == nil ? "Close Reader" : "Close Saved Page", symbol: article.saved == nil ? "doc.plaintext.fill" : "eyeglasses", tint: Design.accent) { model.closeReader(tab) }
                .accessibilityIdentifier("reader.close")
                .keyboardShortcut("r", modifiers: [.command, .shift])
            VStack(alignment: .leading, spacing: 0) {
                Text(article.site.isEmpty ? "Reader" : article.site).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text((article.saved == nil ? "" : "Saved · ") + "\(article.minutes) min read").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: Design.Space.xs)
            if article.pdf == nil {
                IconButton("Reader Text Options", symbol: "textformat.size") { styling = true }
                    .accessibilityIdentifier("reader.style")
                    .popover(isPresented: $styling) { ReaderStylePanel(model: model) }
            }
            IconButton(reading && !speech.paused ? "Pause reading aloud" : "Listen", symbol: reading ? (speech.paused ? "play.fill" : "pause.fill") : "speaker.wave.2", tint: reading ? Design.accent : nil) { speech.toggle(article) }
            IconButton("Translate", symbol: "translate") { translating = true }
            Menu {
                Button("Find in Text", systemImage: "magnifyingglass") { model.focus(tab); model.findOnPage(tab) }.accessibilityIdentifier("reader.find")
                if let saved = article.saved { savedActions(saved) } else if model.pageURL(tab) != nil {
                    Button("Add to Reading List", systemImage: "eyeglasses") { model.addToReadingList(tab: tab) }
                }
                Button("Save as PDF", systemImage: "doc.richtext") { save(.pdf) }
                if article.pdf == nil { Button("Save as HTML", systemImage: "chevron.left.forwardslash.chevron.right") { save(.html) } }
                ShareLink(item: article.url) { Label("Share Page", systemImage: "square.and.arrow.up") }
            } label: { IconLabel(symbol: "ellipsis") }.buttonStyle(.press)
                .accessibilityLabel(article.saved == nil ? "Article actions" : "Saved page actions").accessibilityIdentifier("reader.actions")
        }
        .padding(.horizontal, Design.Space.s).padding(.vertical, Design.Space.xxs)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .background { BrowserBarPlate(tint: model.tint) }
        .overlay(alignment: .bottom) { if reading { FlowDots(active: !speech.paused).padding(.horizontal, Design.Space.l).offset(y: 4).transition(.opacity) } }
        .motion(Design.Motion.quick, value: reading)
    }

    @ViewBuilder private func savedActions(_ id: UUID) -> some View {
        let read = model.reading.shelf[id]?.read == true
        Section {
            Button("Open the Website", systemImage: "globe") { model.openOriginal(article, tab: tab) }
            Button(read ? "Mark as Unread" : "Mark as Read", systemImage: read ? "circle" : "checkmark.circle") { model.reading.mark([id], read: !read) }
            Button("Delete from Reading List", systemImage: "trash", role: .destructive) { model.closeReader(tab); model.reading.delete([id]) }
        }
    }

    private func save(_ format: WebpageFormat) {
        switch format {
        case .pdf:
            if article.pdf != nil { model.saveReader(article, tab: tab, format: .pdf, view: nil); return }
            guard let view = surface.view else { return }
            model.saveReader(article, tab: tab, format: .pdf, view: view)
        default: model.saveReader(article, tab: tab, format: .html, view: nil)
        }
    }
}

/// The colors of a reading theme, the same as in the page's own style.
struct ReaderPaper {
    let theme: ReaderStyle.Theme
    var background: Color { theme == .system ? Color(uiColor: UIColor { Self.color($0.userInterfaceStyle == .dark ? ReaderArticle.colors(.dark).background : ReaderArticle.colors(.light).background) }) : Color(uiColor: Self.color(ReaderArticle.colors(theme).background)) }
    var text: Color { theme == .system ? .primary : Color(uiColor: Self.color(ReaderArticle.colors(theme).text)) }
    private static func color(_ hex: String) -> UIColor { UIColor(rgb: UInt32(hex.dropFirst(), radix: 16) ?? 0xFFFFFF) }
}

/// How an article is set: paper, letters, size, width and lines, each shown as it looks.
private struct ReaderStylePanel: View {
    @ObservedObject var model: BrowserModel
    private var style: ReaderStyle { model.preferences.reader }

    var body: some View {
        PanelSheet("Text and Paper", size: .popover, close: .none) {
            ScrollView {
                VStack(alignment: .leading, spacing: Design.Space.l) {
                    sample
                    papers
                    fonts
                    ValueSlider("Size", value: Binding(get: { Double(style.size) }, set: { value in model.changeReaderStyle { $0.size = Int(value.rounded()) } }),
                                in: Double(ReaderStyle.sizes.lowerBound)...Double(ReaderStyle.sizes.upperBound), step: 1, usual: 20, typed: Double(ReaderStyle.sizes.lowerBound)...Double(ReaderStyle.sizes.upperBound), low: "textformat.size.smaller", high: "textformat.size.larger", format: { "\(Int($0)) pt" })
                    group("Width") { FilterPills(options: ReaderStyle.Width.allCases.map { .init(value: $0, title: $0.rawValue) }, selection: binding(\.width)) }
                    group("Line Spacing") { FilterPills(options: [.init(value: 1.35, title: "Compact"), .init(value: 1.55, title: "Normal"), .init(value: 1.8, title: "Relaxed")], selection: binding(\.lineSpacing)) }
                }
                .padding(Design.Space.l)
            }
            .pageBackground()
        }
    }
    private func binding<Value>(_ path: WritableKeyPath<ReaderStyle, Value>) -> Binding<Value> {
        Binding(get: { style[keyPath: path] }, set: { value in model.changeReaderStyle { $0[keyPath: path] = value } })
    }
    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Design.Space.xs) { Text(title).font(Design.Typography.heading).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader); content() }
    }

    private var sample: some View {
        let paper = ReaderPaper(theme: style.theme), side: CGFloat = style.width == .narrow ? 44 : style.width == .medium ? 26 : 10
        return Text("The quick brown fox jumps over the lazy dog, and the page stays easy to read.")
            .font(.system(size: CGFloat(style.size), design: Self.design(style.font))).lineSpacing(CGFloat(style.size) * (style.lineSpacing - 1.2)).foregroundStyle(paper.text)
            .lineLimit(3).frame(maxWidth: .infinity, minHeight: 110, alignment: .leading)
            .padding(.horizontal, side).padding(.vertical, Design.Space.m)
            .background(paper.background, in: .rounded()).overlay { RoundedRectangle.rounded().strokeBorder(Design.border, lineWidth: 0.75) }
            .motion(value: style)
            .accessibilityHidden(true)
    }
    private var papers: some View {
        HStack(spacing: Design.Space.s) {
            ForEach(ReaderStyle.Theme.allCases) { theme in
                let paper = ReaderPaper(theme: theme), chosen = style.theme == theme
                Button { Haptics.select(); model.changeReaderStyle { $0.theme = theme } } label: {
                    Text("Aa").font(.headline).foregroundStyle(paper.text)
                        .frame(maxWidth: .infinity, minHeight: Design.Size.touch)
                        .background(paper.background, in: .rounded(Design.Radius.control))
                        .overlay { RoundedRectangle.rounded(Design.Radius.control).strokeBorder(chosen ? Design.accent : Design.border, lineWidth: chosen ? 2.5 : 1) }
                        .overlay(alignment: .topTrailing) { if theme == .system { Image(systemName: "ipad").font(.caption2).foregroundStyle(paper.text.opacity(0.6)).padding(4) } }
                        .scaleEffect(chosen ? 1.04 : 1)
                }
                .buttonStyle(.pressCard).accessibilityLabel(theme.rawValue).accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .motion(Design.Motion.quick, value: style.theme)
    }
    private var fonts: some View {
        HStack(spacing: Design.Space.s) {
            ForEach(ReaderStyle.Font.allCases) { font in
                let chosen = style.font == font
                Button { Haptics.select(); model.changeReaderStyle { $0.font = font } } label: {
                    VStack(spacing: 0) {
                        Text("Ag").font(.system(.title2, design: Self.design(font), weight: .medium)).foregroundStyle(chosen ? Design.accent : Color.primary)
                        Text(font.rawValue).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity, minHeight: Design.Size.primary)
                    .cardSurface(radius: Design.Radius.control, tint: chosen ? Design.accent : nil)
                }
                .buttonStyle(.pressCard).accessibilityLabel(font.rawValue).accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .motion(Design.Motion.quick, value: style.font)
    }
    private static func design(_ font: ReaderStyle.Font) -> Font.Design {
        switch font { case .system: .default; case .serif: .serif; case .rounded: .rounded; case .mono: .monospaced }
    }
}
