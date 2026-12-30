import SwiftUI
import UIKit
import FileManagerCore

/// What the editor's bar shows and does. The text lives in `TextCanvas`; a long one is never handed around here.
@MainActor @Observable final class TextDesk {
    let markdown: Bool
    /// Print jobs of private files do not carry the name.
    @ObservationIgnored private let title: String
    @ObservationIgnored private let draft: TextDraft
    @ObservationIgnored weak var canvas: TextCanvas?
    var typing = false { didSet { if typing != oldValue { changed() } } }
    private(set) var canUndo = false
    private(set) var canRedo = false
    /// Something is selected.
    private(set) var picking = false
    private(set) var count: TextCount?
    private(set) var picked: TextCount?
    /// The size under a pinch.
    var sizing: Double?
    /// Asks for a line to go to.
    var asking = false
    @ObservationIgnored private var counting: Task<Void, Never>?
    @ObservationIgnored private var pickCounting: Task<Void, Never>?

    init(_ draft: TextDraft) {
        self.draft = draft
        let entry = draft.file.entry
        markdown = ["md", "markdown"].contains((entry.name as NSString).pathExtension.lowercased())
        title = entry.vaultID == nil ? entry.displayedName : "Document"
    }
    var lineCount: Int { canvas?.lines.count ?? 1 }
    var line: Int { canvas.map { $0.lines.number(at: $0.view.selectedRange.location) } ?? 1 }

    // MARK: What the canvas tells

    func changed() {
        let undo = canvas?.view.undoManager, can = (undo?.canUndo ?? false, undo?.canRedo ?? false)
        if canUndo != can.0 { canUndo = can.0 }
        if canRedo != can.1 { canRedo = can.1 }
        recount()
    }
    func recount() {
        counting?.cancel()
        let pause = count == nil ? 0 : 700
        counting = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(pause)) } catch { return }
            guard let self else { return }
            self.draft.settle(); self.canvas?.rested()
            let text = self.draft.text
            guard let made = try? await BackgroundWork.run(priority: .utility, { try Self.count(text) }), !Task.isCancelled else { return }
            self.count = made
        }
    }
    func selected() {
        guard let view = canvas?.view else { return }
        let range = view.selectedRange
        if picking != (range.length > 0) { picking = range.length > 0 }
        pickCounting?.cancel()
        guard picking else { if picked != nil { picked = nil }; return }
        pickCounting = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let view = self?.canvas?.view, view.selectedRange == range else { return }
            let text = view.textStorage.mutableString.substring(with: range)
            guard let made = try? await BackgroundWork.run(priority: .utility, { try Self.count(text) }), !Task.isCancelled else { return }
            self?.picked = made
        }
    }
    nonisolated static func count(_ text: String) throws -> TextCount {
        let shape = try MetadataReader.textShape(text)
        return TextCount(words: try MetadataReader.wordCount(text), characters: shape.characters, lines: shape.lines)
    }

    // MARK: Tools

    private func perform(_ make: (NSString, NSRange) -> TextEdit?) {
        guard let canvas else { return }
        canvas.perform(make(canvas.view.textStorage.mutableString, canvas.view.selectedRange))
    }
    func undo() { canvas?.view.undoManager?.undo(); changed() }
    func redo() { canvas?.view.undoManager?.redo(); changed() }
    func duplicate() { perform(TextEdits.duplicate) }
    func deleteLine() { perform(TextEdits.delete) }
    func move(up: Bool) { perform { TextEdits.move($0, $1, up: up) } }
    func indent(out: Bool) { perform { TextEdits.indent($0, $1, out: out) } }
    /// A tab at the cursor; lines that are selected move in.
    func tab() { perform { text, range in range.length > 0 && TextEdits.block(text, range).length > text.paragraphRange(for: NSRange(location: range.location, length: 0)).length ? TextEdits.indent(text, range, out: false) : TextEdits.insert("\t", range) } }
    func tidy(_ kind: TextEdits.Tidy) { perform { TextEdits.tidy($0, $1, kind) } }
    func change(_ kind: TextEdits.Letters) { perform { TextEdits.change($0, $1, kind) } }
    func mark(_ mark: TextEdits.Mark) { perform { TextEdits.mark($0, $1, mark) } }
    func prefix(_ prefix: TextEdits.Prefix) { perform { TextEdits.prefix($0, $1, prefix) } }
    func link() { perform(TextEdits.link) }
    func insert(_ words: String) { perform { TextEdits.insert(words, $1) } }
    func insertDate(date: Bool, time: Bool) {
        insert(Date.now.formatted(date: date ? .long : .omitted, time: time ? .shortened : .omitted))
    }
    func selectAll() {
        guard let view = canvas?.view else { return }
        view.becomeFirstResponder(); view.selectAll(nil)
    }
    func copyAll() {
        guard let canvas else { return }
        UIPasteboard.general.string = canvas.view.text
        Haptics.success()
    }
    func find(replacing: Bool) { canvas?.view.findInteraction?.presentFindNavigator(showingReplace: replacing && canvas?.view.isEditable == true) }
    func hideKeyboard() { canvas?.view.resignFirstResponder() }
    func showKeyboard() { canvas?.view.becomeFirstResponder() }
    func print() {
        guard let canvas else { return }
        // On paper the ink is black, whatever the page is on the screen.
        let text = NSMutableAttributedString(attributedString: canvas.view.textStorage)
        text.addAttribute(.foregroundColor, value: UIColor.black, range: NSRange(location: 0, length: text.length))
        let formatter = UISimpleTextPrintFormatter(attributedText: text)
        formatter.perPageContentInsets = UIEdgeInsets(top: 54, left: 54, bottom: 54, right: 54)
        let info = UIPrintInfo.printInfo()
        info.jobName = title; info.outputType = .general
        let controller = UIPrintInteractionController()
        controller.printInfo = info; controller.printFormatter = formatter
        Corners.makeWay(in: canvas.window)
        controller.present(from: CGRect(x: canvas.bounds.midX, y: canvas.bounds.maxY - canvas.insets.bottom, width: 1, height: 1), in: canvas, animated: true)
    }
}
