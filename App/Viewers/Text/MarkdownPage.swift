import SwiftUI
import UIKit
import FileManagerCore

/// A Markdown file as it will look. Pictures and links are named and not loaded or opened: a file must not be able to
/// tell anyone that it was read.
struct MarkdownPage: View {
    let text: String
    /// Counts the changes, instead of comparing texts.
    let edits: Int
    let look: TextLook
    let insets: EdgeInsets
    let finding: Int
    @State private var page: MarkdownText?
    @State private var failure: String?
    private static let limit = 1_048_576
    private struct Request: Equatable { let look: TextLook, edits: Int }
    var body: some View {
        ZStack {
            if let page { MarkdownView(page: page, look: look, insets: insets, finding: finding) }
            else if let failure { EmptyState("No Preview", symbol: "eye.slash", message: failure) }
            else { LoadingState("Preparing the preview…") }
        }
        .task(id: Request(look: look, edits: edits)) {
            guard text.utf8.count <= Self.limit else { failure = "Only Markdown files up to " + Format.bytes(Self.limit) + " are shown as a page."; return }
            let text = text, style = TextStyle(look)
            do { page = try await BackgroundWork.run { try MarkdownText(text, style) } }
            catch is CancellationError {} catch { failure = "This Markdown could not be read." }
        }
    }
}

private struct MarkdownView: UIViewRepresentable {
    let page: MarkdownText
    let look: TextLook
    let insets: EdgeInsets
    let finding: Int
    final class Coordinator { weak var page: MarkdownText?; var finding: Int; init(_ finding: Int) { self.finding = finding } }
    func makeCoordinator() -> Coordinator { Coordinator(finding) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false; view.isFindInteractionEnabled = true; view.alwaysBounceVertical = true; view.backgroundColor = .clear
        view.contentInsetAdjustmentBehavior = .never; view.accessibilityIdentifier = "text.markdownPage"
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        let told = context.coordinator
        view.overrideUserInterfaceStyle = look.page.style
        let edges = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        if view.contentInset != edges { view.contentInset = edges; view.verticalScrollIndicatorInsets = edges }
        if told.page !== page {
            let first = told.page == nil
            told.page = page; view.textStorage.setAttributedString(page.text)
            if first { view.contentOffset = CGPoint(x: 0, y: -edges.top) }
        }
        if told.finding != finding { told.finding = finding; view.findInteraction?.presentFindNavigator(showingReplace: false) }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let size = proposal.replacingUnspecifiedDimensions(), side = max(Design.Space.l, (size.width - Design.Size.column) / 2)
        let margins = UIEdgeInsets(top: Design.Space.l, left: side, bottom: Design.Space.xl, right: side)
        if uiView.textContainerInset != margins { uiView.textContainerInset = margins }
        return size
    }
}

/// Markdown laid out as text: headings, lists, quotes, code and tables, each paragraph in its own direction.
final class MarkdownText: @unchecked Sendable {
    let text: NSAttributedString

    init(_ source: String, _ style: TextStyle) throws {
        let parsed = try AttributedString(markdown: source, options: .init(allowsExtendedAttributes: false, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible))
        let result = NSMutableAttributedString(), size = style.font.pointSize
        var block: Int?, item: Int?, row: Int?, start = 0, rightward = false
        var shape = Shape()
        /// Now that all its letters are there, a paragraph gets its shape.
        func finish() {
            let range = NSRange(location: start, length: result.length - start)
            guard range.length > 0 else { return }
            if !shape.code { rightward = TextDirection.first(result.string as NSString, range) ?? rightward }
            result.addAttribute(.paragraphStyle, value: shape.paragraph(style, rightward: rightward && !shape.code), range: range)
        }
        for run in parsed.runs {
            try Task.checkCancellation()
            let parts = run.presentationIntent?.components ?? []
            var next = Shape(parts), words = String(parsed[run.range].characters)
            if parts.first?.identity != block || result.length == 0 {
                let line = parts.first { if case .tableRow = $0.kind { true } else if case .tableHeaderRow = $0.kind { true } else { false } }?.identity
                if let line, line == row { result.append(NSAttributedString(string: "\t", attributes: [.font: style.font])) }
                else {
                    if result.length > 0 { result.append(NSAttributedString(string: "\n", attributes: [.font: style.font])) }
                    finish(); start = result.length
                }
                block = parts.first?.identity; row = line
                if let entry = parts.first(where: { if case .listItem = $0.kind { true } else { false } }), entry.identity != item {
                    item = entry.identity
                    var sign = next.ordered.map { "\($0)." } ?? "•"
                    // The parser leaves the boxes of a checklist as they are written.
                    if words.hasPrefix("[ ] ") { sign = "☐"; words.removeFirst(4) } else if words.lowercased().hasPrefix("[x] ") { sign = "☑"; words.removeFirst(4) }
                    result.append(NSAttributedString(string: sign + "\t", attributes: [.font: style.font, .foregroundColor: Design.uiAccent]))
                    next.marked = true
                }
                shape = next
            }
            if shape.code, words.hasSuffix("\n") { words.removeLast() }
            if shape.rule { words = "―――――" }
            // Lines within a paragraph.
            words = words.replacingOccurrences(of: "\n", with: "\u{2028}")
            result.append(NSAttributedString(string: words, attributes: Self.attributes(run, shape, style, size)))
        }
        finish()
        text = result
    }

    private static func attributes(_ run: AttributedString.Runs.Run, _ shape: Shape, _ style: TextStyle, _ size: CGFloat) -> [NSAttributedString.Key: Any] {
        let inline = run.inlinePresentationIntent ?? [], large = size * shape.scale
        var traits: UIFontDescriptor.SymbolicTraits = []
        if shape.scale > 1 || shape.header || inline.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
        if inline.contains(.emphasized) { traits.insert(.traitItalic) }
        let code = shape.code || inline.contains(.code)
        var font = code ? UIFont.monospacedSystemFont(ofSize: large * 0.92, weight: .regular) : style.font.withSize(large)
        if !traits.isEmpty, let changed = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits)) { font = UIFont(descriptor: changed, size: 0) }
        var result: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: shape.quote || shape.rule ? UIColor.secondaryLabel : style.ink]
        if code { result[.backgroundColor] = UIColor.tertiarySystemFill }
        if inline.contains(.strikethrough) { result[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if run.link != nil || run.imageURL != nil { result[.foregroundColor] = Design.uiAccent }
        if run.link != nil { result[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        return result
    }

    /// What a block of the page is.
    private struct Shape {
        var scale: CGFloat = 1, depth = 0, ordered: Int?, quote = false, code = false, rule = false, header = false, marked = false, table = false
        init(_ parts: [PresentationIntent.IntentType] = []) {
            var place: Int?
            for part in parts {
                switch part.kind {
                case .header(let level): scale = [1.8, 1.5, 1.3, 1.15, 1.08, 1.04][min(max(1, level), 6) - 1]
                case .listItem(let ordinal): if place == nil { place = ordinal }
                case .orderedList: depth += 1; if depth == 1 { ordered = place }
                case .unorderedList: depth += 1
                case .blockQuote: quote = true
                case .codeBlock: code = true
                case .thematicBreak: rule = true
                case .tableHeaderRow: header = true; table = true
                case .tableRow: table = true
                default: break
                }
            }
        }
        func paragraph(_ style: TextStyle, rightward: Bool) -> NSParagraphStyle {
            let made = style.paragraph(rightward: rightward).mutableCopy() as! NSMutableParagraphStyle, size = style.font.pointSize, step = size * 1.7
            let edge = CGFloat(depth) * step + (quote ? step : 0)
            made.headIndent = edge; made.firstLineHeadIndent = marked ? edge - step : edge
            if marked { made.tabStops = [NSTextTab(textAlignment: .natural, location: edge)] }
            if table { made.tabStops = (1...12).map { NSTextTab(textAlignment: .natural, location: CGFloat($0) * size * 9) } }
            if rule { made.alignment = .center }
            made.paragraphSpacingBefore = scale > 1 ? size * 0.9 : 0
            made.paragraphSpacing = depth > 0 || table ? size * 0.25 : size * 0.7
            return made
        }
    }
}
