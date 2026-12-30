import SwiftUI
import UIKit

/// The address while it is edited: one line that scrolls sideways under the finger. It is a text view
/// (a scroll view), not a text field, so a drag anywhere on it scrolls the address, also while text is
/// selected; a drag on a selection handle moves the selection, and the line follows the handle past its
/// edges. Return goes; line breaks in pasted text become spaces.
struct AddressEditor: UIViewRepresentable {
    @Binding var text: String
    /// The browser wants this address edited (true) or not.
    let focused: Bool
    let placeholder: String
    /// The text view started or stopped editing by itself (a tap elsewhere, the keyboard's dismiss key).
    var focusChanged: (Bool) -> Void
    var submit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(editor: self) }

    func makeUIView(context: Context) -> AddressTextView {
        let view = AddressTextView()
        view.delegate = context.coordinator
        view.accessibilityIdentifier = "browser.address"
        view.accessibilityLabel = "Address"
        return view
    }

    func updateUIView(_ view: AddressTextView, context: Context) {
        context.coordinator.editor = self
        view.placeholder = placeholder
        // Never while a word is being composed: that would end the composition.
        if view.markedTextRange == nil, view.text != text { view.text = text; view.textChanged() }
        if !focused { context.coordinator.ended = false }
        if focused, !view.isFirstResponder, !context.coordinator.ended {
            // Once SwiftUI has placed it: a view outside a window cannot become first responder.
            let coordinator = context.coordinator
            Task { @MainActor [weak view, weak coordinator] in
                guard let view, let coordinator, view.window != nil, !view.isFirstResponder, coordinator.editor.focused, !coordinator.ended else { return }
                guard view.becomeFirstResponder() else { return }
                // An address is replaced by what is typed; a shortcut ("w ") is gone on with.
                let start = view.text.hasSuffix(" ") ? view.endOfDocument : view.beginningOfDocument
                view.selectedTextRange = view.textRange(from: start, to: view.endOfDocument)
            }
        } else if !focused, view.isFirstResponder {
            // Never during SwiftUI's update: the keyboard's notifications start another update inside this one, and the
            // two went round for ever (iPadOS 27.3.1: every website froze the app after Go).
            let coordinator = context.coordinator
            Task { @MainActor [weak view, weak coordinator] in
                guard let view, let coordinator, view.isFirstResponder, !coordinator.editor.focused else { return }
                view.resignFirstResponder()
            }
        }
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var editor: AddressEditor
        /// Editing ended by itself and the browser has not heard of it yet: it must not begin again meanwhile.
        var ended = false

        init(editor: AddressEditor) { self.editor = editor }

        func textViewDidBeginEditing(_ textView: UITextView) { if !editor.focused { editor.focusChanged(true) } }
        /// A moment later: SwiftUI also ends the editing itself, in the middle of an update, when it takes the bar of a tab away.
        func textViewDidEndEditing(_ textView: UITextView) {
            guard editor.focused else { return }
            ended = true
            Task { @MainActor [weak textView] in if self.editor.focused, textView?.isFirstResponder != true { self.editor.focusChanged(false) } }
        }

        func textViewDidChange(_ textView: UITextView) {
            (textView as? AddressTextView)?.textChanged()
            if editor.text != textView.text { editor.text = textView.text }
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if text == "\n" { editor.submit(); return false }
            guard text.contains(where: \.isNewline) else { return true }
            // Pasted lines join into one.
            let joined = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            if let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
               let end = textView.position(from: start, offset: range.length),
               let span = textView.textRange(from: start, to: end) {
                textView.replace(span, withText: joined)
                textViewDidChange(textView)
            }
            return false
        }
    }
}

/// A one-line text view: no wrapping, as wide as its text, centred in its height.
final class AddressTextView: UITextView {
    var placeholder = "" { didSet { if placeholderLabel.text != placeholder { placeholderLabel.text = placeholder } } }
    private let placeholderLabel = UILabel()

    init() {
        // TextKit 1, laid out on one unbounded line, so the content is exactly as wide as the text.
        let storage = NSTextStorage(), layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.maximumNumberOfLines = 1
        container.lineBreakMode = .byClipping
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        font = .preferredFont(forTextStyle: .body)
        adjustsFontForContentSizeCategory = true
        backgroundColor = .clear
        textColor = .label
        tintColor = UIColor(Design.accent)
        keyboardType = .webSearch
        returnKeyType = .go
        autocapitalizationType = .none
        autocorrectionType = .no
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        isScrollEnabled = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        contentInsetAdjustmentBehavior = .never
        textContainerInset = .zero
        // The line has no end to be aligned to: with an Arabic keyboard a natural one starts far outside on the right.
        // The words themselves still run from right to left.
        textAlignment = .left
        placeholderLabel.font = font
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.isAccessibilityElement = false
        addSubview(placeholderLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func textChanged() {
        placeholderLabel.isHidden = !text.isEmpty
        setNeedsLayout()
    }

    /// Always inside the field, also where the system would put it at the other end of an empty line.
    override func caretRect(for position: UITextPosition) -> CGRect {
        var caret = super.caretRect(for: position)
        let last = max(bounds.width, contentSize.width) - caret.width
        if bounds.width > 0, !caret.isNull { caret.origin.x = text.isEmpty ? 0 : min(max(0, caret.minX), last) }
        return caret
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let line = font?.lineHeight ?? 22
        let top = max(0, ((bounds.height - line) / 2).rounded(.down))
        if textContainerInset.top != top { textContainerInset = UIEdgeInsets(top: top, left: 0, bottom: 0, right: 0) }
        // One line, as wide as the text (with room for the caret at its end), never taller than the view.
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer).width
        let size = CGSize(width: max(bounds.width, (used + 4).rounded(.up)), height: bounds.height)
        if contentSize != size { contentSize = size }
        if contentOffset.y != 0 { contentOffset.y = 0 }
        placeholderLabel.frame = CGRect(x: 0, y: top, width: bounds.width, height: line)
    }
}
