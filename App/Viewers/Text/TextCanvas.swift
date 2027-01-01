import SwiftUI
import UIKit

/// The text itself: UIKit's text view, which lays out only what is seen, with line numbers beside it and, for lines
/// that do not wrap, a slide sideways around it.
@MainActor final class TextCanvas: UIView, UITextViewDelegate, UIGestureRecognizerDelegate {
    let view = EditorTextView(frame: .zero, textContainer: nil)
    private let slide = UIScrollView(), gutter = LineGutter(), watch = StorageWatch()
    private weak var desk: TextDesk?
    private let draft: TextDraft
    private(set) var look: TextLook
    private(set) var lines: TextLines
    private var style: TextStyle
    var insets = UIEdgeInsets.zero { didSet { if insets != oldValue { inset(from: oldValue) } } }

    /// Texts up to here are taken over with every key. Longer ones when typing pauses.
    private static let prompt = 200_000
    /// The widest a line gets that does not wrap; what is wider could not be drawn.
    private static let widest: CGFloat = 8_000
    /// Changed and not looked at yet, in the text as it is now.
    private var edited: NSRange?
    /// What Undo brings back can wear the look it had when it was deleted.
    private var redress = false, restyled = false
    private var busy = false, waiting = false
    private var lineWidth: CGFloat = 0
    /// The first letter reads from the right: so does a text that is wider than the window.
    private var beginsRight: Bool
    private var placed = false

    init(_ desk: TextDesk, _ draft: TextDraft, _ ready: DressedText) {
        let look = ready.look
        self.desk = desk; self.draft = draft; self.look = look; lines = ready.outline.lines; style = TextStyle(look)
        beginsRight = look.direction == .right || (look.direction == .automatic && ready.outline.right.first?.location == 0)
        super.init(frame: .zero)
        view.backgroundColor = .clear; view.alwaysBounceVertical = true; view.contentInsetAdjustmentBehavior = .never
        view.isFindInteractionEnabled = true; view.keyboardDismissMode = .interactive
        view.isEditable = !draft.locked
        view.allowedWritingToolsResultOptions = .plainText
        view.accessibilityIdentifier = "editor.text"; view.accessibilityLabel = "Text"
        view.desk = desk
        if ready.text.length == 0 { view.font = style.font; view.textColor = style.ink } else { view.textStorage.setAttributedString(ready.text) }
        view.typingAttributes = style.attributes(rightward: beginsRight)
        view.selectedRange = NSRange(location: 0, length: 0)
        view.delegate = self
        watch.edited = { [weak self] range, delta in self?.stored(range, delta) }
        view.textStorage.delegate = watch
        view.didLayout = { [weak self] in self?.gutter.setNeedsDisplay() }
        slide.contentInsetAdjustmentBehavior = .never; slide.isDirectionalLockEnabled = true; slide.scrollsToTop = false; slide.delegate = self
        slide.addSubview(view); addSubview(slide); addSubview(gutter)
        gutter.canvas = self
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.delegate = self; addGestureRecognizer(pinch)
        behave(); measure()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (canvas: TextCanvas, _) in canvas.restyle() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Look

    func apply(_ next: TextLook) {
        guard next != look else { return }
        let old = look
        look = next
        if (old.corrects, old.smart, old.page) != (next.corrects, next.smart, next.page) { behave(); if view.isFirstResponder { view.reloadInputViews() } }
        if (old.size, old.font, old.ink, old.spacing) != (next.size, next.font, next.ink, next.spacing) || (old.direction, old.alignment) != (next.direction, next.alignment) {
            restyle(turned: old.direction != next.direction)
        } else if old.wraps != next.wraps { keepingPlace { measure(); setNeedsLayout(); layoutIfNeeded() } }
        gutter.setNeedsDisplay(); setNeedsLayout()
    }
    private func behave() {
        view.overrideUserInterfaceStyle = look.page.style; gutter.overrideUserInterfaceStyle = look.page.style
        view.autocorrectionType = look.corrects ? .default : .no; view.spellCheckingType = look.corrects ? .default : .no
        view.inlinePredictionType = look.corrects ? .default : .no
        view.smartQuotesType = look.smart ? .default : .no; view.smartDashesType = look.smart ? .default : .no
    }
    private func restyle(turned: Bool = false) {
        style = TextStyle(look); restyled = true
        let storage = view.textStorage, all = NSRange(location: 0, length: storage.length)
        guard all.length > 0 else {
            view.font = style.font; view.textColor = style.ink; view.typingAttributes = style.attributes(rightward: look.direction == .right)
            return
        }
        var right: [NSRange] = []
        if look.direction == .automatic {
            if turned { right = TextOutline(units: storage.mutableString.units(all)).right }
            else { storage.enumerateAttribute(.paragraphStyle, in: all) { value, range, _ in if (value as? NSParagraphStyle)?.baseWritingDirection == .rightToLeft { right.append(range) } } }
        }
        keepingPlace {
            storage.beginEditing(); style.dress(storage, right: right); storage.endEditing()
            measure(); setNeedsLayout(); layoutIfNeeded()
        }
        // What is typed next takes the new look too, also where there is no letter to take it from.
        let here = (view.typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.baseWritingDirection == .rightToLeft
        view.typingAttributes = style.attributes(rightward: look.direction == .automatic ? here : look.direction == .right)
        followCursor()
    }
    /// What stands at the top stays there while the text takes another shape.
    private func keepingPlace(_ change: () -> Void) {
        let edge = view.contentOffset.y + insets.top
        guard edge > 1, let place = view.closestPosition(to: CGPoint(x: view.bounds.midX, y: edge + 8)) else { return change() }
        change()
        let line = view.caretRect(for: place)
        guard line.minY.isFinite else { return }
        view.setContentOffset(CGPoint(x: 0, y: max(-insets.top, min(line.minY - insets.top, view.contentSize.height + insets.bottom - bounds.height))), animated: false)
    }

    // MARK: Place

    private func measure() {
        guard !look.wraps else { lineWidth = 0; return }
        var width: CGFloat = 0
        for line in lines.longest(6) where width < Self.widest {
            width = max(width, line.length > 4_000 ? Self.widest : view.textStorage.attributedSubstring(from: line).size().width)
        }
        lineWidth = min(Self.widest, width.rounded(.up) + 24)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0 else { return }
        let beside = look.numbers ? gutter.width(lines.count, style.font.pointSize) : 0, atRight = look.direction == .right
        let margins = UIEdgeInsets(top: Design.Space.s, left: Design.Space.m + (atRight ? 0 : beside), bottom: Design.Space.l, right: Design.Space.m + (atRight ? beside : 0))
        if view.textContainerInset != margins { view.textContainerInset = margins }
        let width = max(bounds.width, lineWidth > 0 ? lineWidth + margins.left + margins.right + 2 * view.textContainer.lineFragmentPadding : 0)
        slide.frame = bounds; slide.contentSize = CGSize(width: width, height: bounds.height); slide.isScrollEnabled = width > bounds.width
        let frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        if view.frame != frame { view.frame = frame }
        gutter.isHidden = !look.numbers
        gutter.frame = CGRect(x: atRight ? bounds.width - beside - Design.Space.xs : 0, y: 0, width: beside + Design.Space.xs, height: bounds.height)
        if !placed { placed = true; if beginsRight, width > bounds.width { slide.contentOffset.x = width - bounds.width } }
        else if slide.contentOffset.x > width - bounds.width { slide.contentOffset.x = width - bounds.width }
        placeIndicator()
    }
    private func inset(from old: UIEdgeInsets) {
        let top = view.contentOffset.y <= 1 - old.top
        view.contentInset = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
        placeIndicator()
        if top { view.contentOffset.y = -insets.top } else if insets.bottom > old.bottom { followCursor() }
    }
    /// The scroll bar stays at the window's edge while the lines slide.
    private func placeIndicator() {
        view.verticalScrollIndicatorInsets = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: max(0, view.frame.width - bounds.width - slide.contentOffset.x))
    }
    func scrollViewDidScroll(_ scroll: UIScrollView) {
        if scroll === slide { placeIndicator(); gutter.slid = slide.contentOffset.x > 1 }
        if look.numbers { gutter.setNeedsDisplay() }
    }
    private func followCursor() {
        guard view.isFirstResponder else { return }
        view.scrollRangeToVisible(view.selectedRange); followSideways()
    }
    private func followSideways() {
        guard slide.isScrollEnabled, view.isFirstResponder, let end = view.selectedTextRange?.end else { return }
        let cursor = view.caretRect(for: end)
        guard cursor.minX.isFinite else { return }
        slide.scrollRectToVisible(CGRect(x: cursor.minX - 60, y: 0, width: 120, height: 1), animated: false)
    }

    private var pinchedFrom = 0.0
    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        if pinch.state == .began { pinchedFrom = look.size }
        guard pinch.state == .began || pinch.state == .changed || pinch.state == .ended else { desk?.sizing = nil; return }
        let size = min(TextLook.sizes.upperBound, max(TextLook.sizes.lowerBound, (pinchedFrom * pinch.scale).rounded()))
        if desk?.sizing != size { desk?.sizing = size }
        // A long text changes once, when the fingers leave.
        if pinch.state == .ended || view.textStorage.length <= Self.prompt, look.size != size { TextLookStore.shared.look.size = size }
        if pinch.state == .ended { desk?.sizing = nil }
    }
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { false }

    // MARK: Changes

    /// Called inside each change of the text, whoever made it.
    private func stored(_ range: NSRange, _ delta: Int) {
        lines.update(view.textStorage.mutableString, edited: range, delta: delta)
        if var before = edited {
            if range.location <= before.location { before.location = max(range.location, before.location + delta) } else if range.location < NSMaxRange(before) { before.length = max(0, before.length + delta) }
            edited = NSUnionRange(before, range)
        } else { edited = range }
        if restyled, let undo = view.undoManager, undo.isUndoing || undo.isRedoing { redress = true }
        guard !waiting else { return }
        waiting = true
        // Undo, Replace All and others do not all tell the delegate.
        DispatchQueue.main.async { [weak self] in self?.waiting = false; self?.changed() }
    }
    func textViewDidChange(_ textView: UITextView) { changed() }
    private func changed() {
        guard let range = edited else { return }
        let storage = view.textStorage
        draft.touch(atOnce: storage.length <= Self.prompt) { storage.string }
        // Not into a word that is still being composed; its end is a change of its own.
        if view.markedTextRange == nil { edited = nil; direct(range) }
        if look.numbers { setNeedsLayout(); gutter.setNeedsDisplay() }
        desk?.changed()
    }
    /// The changed paragraphs take the direction of their language, and so do lines without letters behind them.
    private func direct(_ range: NSRange) {
        let storage = view.textStorage, text = storage.mutableString, length = storage.length
        let start = min(range.location, length), touched = NSRange(location: start, length: min(range.length, length - start))
        let whole = redress || touched.length == length
        redress = false
        guard length > 0 else { return }
        guard look.direction == .automatic else {
            if whole { storage.setAttributes(style.attributes(rightward: look.direction == .right), range: touched) }
            return
        }
        func reads(_ place: Int) -> Bool { (storage.attribute(.paragraphStyle, at: place, effectiveRange: nil) as? NSParagraphStyle)?.baseWritingDirection == .rightToLeft }
        let first = text.paragraphRange(for: touched)
        var right = first.location > 0 && reads(first.location - 1), place = first.location, changes: [(NSRange, Bool)] = []
        while place < length {
            let line = text.paragraphRange(for: NSRange(location: place, length: 0)), own = TextDirection.first(text, line), behind = place >= NSMaxRange(first)
            if behind, own != nil { break }
            right = own ?? right
            var run = NSRange()
            let kept = storage.attribute(.paragraphStyle, at: place, longestEffectiveRange: &run, in: line) as? NSParagraphStyle
            let same = kept == style.paragraph(rightward: right) && NSEqualRanges(run, line)
            if behind, same { break }
            if !same { changes.append((line, right)) }
            place = NSMaxRange(line)
        }
        guard whole || !changes.isEmpty else { return }
        storage.beginEditing()
        if whole { storage.addAttributes([.font: style.font, .foregroundColor: style.ink], range: touched) }
        for (line, right) in changes { storage.addAttribute(.paragraphStyle, value: style.paragraph(rightward: right), range: line) }
        storage.endEditing()
        // The cursor may stand behind the last letter, where no letter tells it.
        if let last = changes.last, NSMaxRange(last.0) == length, view.selectedRange == NSRange(location: length, length: 0) { view.typingAttributes = style.attributes(rightward: last.1) }
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        followSideways(); desk?.selected()
        if look.numbers { gutter.setNeedsDisplay() }
    }
    func textViewDidBeginEditing(_ textView: UITextView) { desk?.typing = true }
    func textViewDidEndEditing(_ textView: UITextView) { desk?.typing = false; draft.settle() }
    func textView(_ textView: UITextView, shouldChangeTextInRanges ranges: [NSValue], replacementText text: String) -> Bool {
        guard text == "\n", !busy, ranges.count == 1, view.markedTextRange == nil,
              let edit = TextEdits.newLine(view.textStorage.mutableString, ranges[0].rangeValue, markdown: desk?.markdown == true) else { return true }
        perform(edit)
        return false
    }
    func textView(_ textView: UITextView, editMenuForTextInRanges ranges: [NSValue], suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard view.isEditable, view.selectedRange.length > 0 else { return nil }
        func menu(_ title: String, _ kinds: [TextEdits.Letters]) -> UIMenu {
            UIMenu(title: title, children: kinds.map { kind in UIAction(title: kind.title) { [weak self] _ in self?.desk?.change(kind) } })
        }
        return UIMenu(children: suggestedActions + [menu("Letter Case", TextEdits.Letters.cases), menu("Arabic", TextEdits.Letters.arabic)])
    }

    // MARK: For the desk

    /// One step of Undo. The text view makes the change itself, so that it can also take it back.
    func perform(_ edit: TextEdit?) {
        guard let edit, view.isEditable else { return }
        view.unmarkText()
        guard let start = view.position(from: view.beginningOfDocument, offset: edit.range.location), let end = view.position(from: start, offset: edit.range.length),
              let range = view.textRange(from: start, to: end) else { return }
        busy = true
        view.replace(range, withText: edit.replacement)
        busy = false
        let length = view.textStorage.length, place = min(edit.selection.location, length)
        view.selectedRange = NSRange(location: place, length: min(edit.selection.length, length - place))
        changed()
        view.scrollRangeToVisible(view.selectedRange)
    }
    func show(line number: Int) {
        let line = lines.range(number), text = view.textStorage.mutableString
        let body = NSRange(location: line.location, length: line.length - (TextEdits.ending(text, line)?.utf16.count ?? 0))
        if view.isEditable { view.becomeFirstResponder() }
        view.selectedRange = body
        view.scrollRangeToVisible(NSRange(location: line.location, length: 0))
        // With some of what stands before it.
        guard let place = view.position(from: view.beginningOfDocument, offset: line.location) else { return }
        let top = view.caretRect(for: place).minY, free = bounds.height - insets.top - insets.bottom
        guard top.isFinite else { return }
        view.setContentOffset(CGPoint(x: 0, y: max(-insets.top, min(top - insets.top - free / 4, view.contentSize.height + insets.bottom - bounds.height))), animated: false)
        followSideways()
    }
    /// The page goes: what was typed last is taken over.
    func close() { draft.settle(); view.resignFirstResponder() }
    /// Typing has paused.
    func rested() {
        guard !look.wraps else { return }
        let before = lineWidth
        measure()
        if lineWidth != before { setNeedsLayout() }
    }
    fileprivate var numberInk: UIColor { look.page == .system ? .secondaryLabel : style.ink.withAlphaComponent(0.55) }
    fileprivate var ground: UIColor { look.page.color ?? Design.uiCanvas }
    /// The lines on screen: number, baseline and whether the cursor is in it.
    fileprivate func seen() -> [(number: Int, baseline: CGFloat, here: Bool)] {
        guard let manager = view.textLayoutManager, let content = manager.textContentManager, let range = manager.textViewportLayoutController.viewportRange else { return [] }
        let shift = view.textContainerInset.top - view.contentOffset.y, bottom = bounds.height, current = lines.number(at: view.selectedRange.location), document = content.documentRange.location
        var found: [(Int, CGFloat, Bool)] = []
        manager.enumerateTextLayoutFragments(from: range.location, options: []) { [lines] fragment in
            let frame = fragment.layoutFragmentFrame, top = frame.minY + shift
            guard top < bottom, let first = fragment.textLineFragments.first else { return top < bottom }
            let offset = content.offset(from: document, to: fragment.rangeInElement.location), number = lines.number(at: offset)
            if lines.range(number).location == offset { found.append((number, top + first.typographicBounds.minY + first.glyphOrigin.y, number == current)) }
            // The empty line behind the last line ending belongs to the paragraph before it.
            if number == lines.count - 1, lines.range(lines.count).length == 0, fragment.textLineFragments.count > 1, let last = fragment.textLineFragments.last, last.characterRange.length == 0 {
                found.append((lines.count, top + last.typographicBounds.minY + last.glyphOrigin.y, current == lines.count))
            }
            return true
        }
        return found
    }
}

/// Hears of every change where the text is stored.
private final class StorageWatch: NSObject, NSTextStorageDelegate {
    /// Set once, before the first change; the text is only ever changed on the main thread.
    nonisolated(unsafe) var edited: (@MainActor (NSRange, Int) -> Void)?
    nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorage.EditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        let edited = edited
        MainActor.assumeIsolated { edited?(editedRange, delta) }
    }
}

/// The numbers beside the lines on screen.
private final class LineGutter: UIView {
    weak var canvas: TextCanvas?
    /// Lines pass under it.
    var slid = false { didSet { if slid != oldValue { setNeedsDisplay() } } }
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false; isOpaque = false; backgroundColor = .clear; contentMode = .redraw; isAccessibilityElement = false
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    private func font(_ size: CGFloat, _ weight: UIFont.Weight = .regular) -> UIFont { .monospacedDigitSystemFont(ofSize: max(9, min(20, size * 0.72)), weight: weight) }
    func width(_ count: Int, _ size: CGFloat) -> CGFloat {
        let digits = max(2, String(count).count)
        return ("0" as NSString).size(withAttributes: [.font: font(size, .semibold)]).width.rounded(.up) * CGFloat(digits) + Design.Space.m
    }
    override func draw(_ rect: CGRect) {
        guard let canvas else { return }
        if slid { canvas.ground.setFill(); UIRectFill(bounds) }
        let size = canvas.view.typingAttributes[.font].flatMap { ($0 as? UIFont)?.pointSize } ?? 17
        let plain = font(size), strong = font(size, .semibold), ink = canvas.numberInk
        for line in canvas.seen() {
            let font = line.here ? strong : plain, text = String(line.number) as NSString
            let words: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: line.here ? Design.uiAccent : ink]
            text.draw(at: CGPoint(x: bounds.width - Design.Space.xs - text.size(withAttributes: words).width, y: line.baseline - font.ascender), withAttributes: words)
        }
    }
}

final class EditorTextView: UITextView {
    weak var desk: TextDesk?
    var didLayout: (() -> Void)?
    override func textViewportLayoutControllerDidLayout(_ controller: NSTextViewportLayoutController) {
        super.textViewportLayoutControllerDidLayout(controller); didLayout?()
    }
    override var keyCommands: [UIKeyCommand]? {
        func command(_ title: String, _ input: String, _ modifiers: UIKeyModifierFlags, _ action: Selector) -> UIKeyCommand {
            let command = UIKeyCommand(title: title, action: action, input: input, modifierFlags: modifiers)
            command.wantsPriorityOverSystemBehavior = true
            return command
        }
        var commands = [command("Go to Line", "l", .command, #selector(goToLine))]
        guard isEditable else { return commands }
        commands += [command("Find and Replace", "f", [.command, .alternate], #selector(replaceWords)),
                     command("Duplicate Line", "d", [.command, .shift], #selector(duplicateLine)), command("Delete Line", "k", [.command, .shift], #selector(deleteLine)),
                     command("Move Line Up", UIKeyCommand.inputUpArrow, [.command, .control], #selector(moveUp)), command("Move Line Down", UIKeyCommand.inputDownArrow, [.command, .control], #selector(moveDown)),
                     command("Outdent", "\t", .shift, #selector(outdent))]
        if desk?.markdown == true { commands += [command("Bold", "b", .command, #selector(bold)), command("Italic", "i", .command, #selector(italic))] }
        return commands
    }
    @objc private func goToLine() { desk?.asking = true }
    @objc private func replaceWords() { desk?.find(replacing: true) }
    @objc private func duplicateLine() { desk?.duplicate() }
    @objc private func deleteLine() { desk?.deleteLine() }
    @objc private func moveUp() { desk?.move(up: true) }
    @objc private func moveDown() { desk?.move(up: false) }
    @objc private func outdent() { desk?.indent(out: true) }
    @objc private func bold() { desk?.mark(.bold) }
    @objc private func italic() { desk?.mark(.italic) }
}

struct TextCanvasView: UIViewRepresentable {
    let desk: TextDesk
    let draft: TextDraft
    let ready: DressedText
    let look: TextLook
    let insets: EdgeInsets
    func makeUIView(context: Context) -> TextCanvas {
        let canvas = TextCanvas(desk, draft, ready)
        desk.canvas = canvas
        return canvas
    }
    func updateUIView(_ canvas: TextCanvas, context: Context) {
        canvas.apply(look)
        canvas.insets = UIEdgeInsets(top: insets.top, left: 0, bottom: insets.bottom, right: 0)
    }
    static func dismantleUIView(_ canvas: TextCanvas, coordinator: ()) { canvas.close() }
}
