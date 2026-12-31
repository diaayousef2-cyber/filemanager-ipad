import XCTest
@testable import FileManager
#if canImport(UIKit)
import FileManagerCore
import UIKit
#endif

/// The text editor's tools, without a screen.
final class TextToolsTests: XCTestCase {
    private func applied(_ edit: TextEdit?, _ text: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let edit else { return text }
        var units = Array(text.utf16)
        units.replaceSubrange(edit.range.location..<NSMaxRange(edit.range), with: Array(edit.replacement.utf16))
        let result = String(decoding: units, as: UTF16.self)
        XCTAssertGreaterThanOrEqual(edit.selection.location, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(NSMaxRange(edit.selection), (result as NSString).length, file: file, line: line)
        return result
    }
    private func at(_ place: Int, _ length: Int = 0) -> NSRange { NSRange(location: place, length: length) }
    private func selected(_ edit: TextEdit?, _ text: String) -> String { edit.map { (applied($0, text) as NSString).substring(with: $0.selection) } ?? "" }

    func testLinesAreFound() {
        XCTAssertEqual(TextLines(Array("".utf16)).starts, [0])
        XCTAssertEqual(TextLines(Array("a\r\nb\n\nج\n".utf16)).starts, [0, 3, 5, 6, 8])
        let lines = TextLines(Array("one\ntwo\nthree".utf16))
        XCTAssertEqual(lines.range(2), at(4, 4)); XCTAssertEqual(lines.range(9), at(8, 5))
        XCTAssertEqual([0, 3, 4, 12, 13].map(lines.number(at:)), [1, 1, 2, 3, 3])
        XCTAssertEqual(lines.number(at: NSNotFound), 3)
        XCTAssertEqual(lines.longest(2), [at(8, 5), at(0, 4)])
        XCTAssertEqual(TextLines.number("١٢", count: 20), 12); XCTAssertEqual(TextLines.number(" 3 ", count: 3), 3)
        for wrong in ["", "0", "4", "-1", "x", "99999999999999"] { XCTAssertNil(TextLines.number(wrong, count: 3), wrong) }
    }

    func testEveryParagraphFollowsItsLanguage() {
        for (text, right) in [("Hello مرحبا", false), ("مرحبا Hello", true), ("# عنوان", true), ("١٢٣ — 😀 سلام", true), ("123 😀 ok", false), ("שלום", true), ("\u{200F}abc", true), ("ﷺ", true), ("𞤀𞤁", true), ("日本", false), ("\u{064B}a", false)] {
            XCTAssertEqual(TextDirection.first(Array(text.utf16)), right, text)
            XCTAssertEqual(TextDirection.first(text as NSString, at(0, text.utf16.count)), right, text)
        }
        for text in ["", "123", "😀🎉", "١٢٣", "---"] { XCTAssertNil(TextDirection.first(Array(text.utf16)), text) }
        // A line without letters goes on as the one before it.
        XCTAssertEqual(TextOutline("abc\nسلام\n\n12\nend\nمع").right, [at(4, 9), at(17, 2)])
        XCTAssertEqual(TextOutline("").right, [])
    }

    func testWholeLinesAreDuplicatedMovedAndDeleted() {
        XCTAssertEqual(applied(TextEdits.duplicate("a\r\nb", at(3)), "a\r\nb"), "a\r\nb\r\nb")
        XCTAssertEqual(applied(TextEdits.duplicate("سطر\nb", at(1)), "سطر\nb"), "سطر\nسطر\nb")
        XCTAssertEqual(applied(TextEdits.move("a\r\nb", at(3), up: true), "a\r\nb"), "b\r\na")
        XCTAssertEqual(applied(TextEdits.move("a\r\nb", at(0), up: false), "a\r\nb"), "b\r\na")
        XCTAssertNil(TextEdits.move("a\nb", at(0), up: true)); XCTAssertNil(TextEdits.move("a\nb", at(2), up: false)); XCTAssertNil(TextEdits.move("", at(0), up: false))
        let two = TextEdits.move("1\n22\n33\n4", at(2, 5), up: false)
        XCTAssertEqual(applied(two, "1\n22\n33\n4"), "1\n4\n22\n33"); XCTAssertEqual(selected(two, "1\n22\n33\n4"), "22\n33")
        XCTAssertEqual(applied(TextEdits.delete("a\r\nb", at(3)), "a\r\nb"), "a"); XCTAssertEqual(applied(TextEdits.delete("a\nb\nc", at(2)), "a\nb\nc"), "a\nc")
        XCTAssertNil(TextEdits.delete("", at(0)))
    }

    func testLinesAreIndentedAndTidied() {
        XCTAssertEqual(applied(TextEdits.indent("a\n\nb", at(0, 4), out: false), "a\n\nb"), "\ta\n\n\tb")
        XCTAssertEqual(applied(TextEdits.indent("\ta\n      b", at(0, 9), out: true), "\ta\n      b"), "a\n  b")
        XCTAssertNil(TextEdits.indent("a", at(0), out: true))
        XCTAssertEqual(applied(TextEdits.tidy("b\r\na\r\nب\r\nا", at(0), .sort), "b\r\na\r\nب\r\nا"), "a\r\nb\r\nا\r\nب")
        XCTAssertEqual(applied(TextEdits.tidy("x10\nx9\n", at(0), .sort), "x10\nx9\n"), "x9\nx10\n")
        XCTAssertEqual(applied(TextEdits.tidy("a\nb\na", at(0), .unique), "a\nb\na"), "a\nb")
        XCTAssertEqual(applied(TextEdits.tidy("a  \r\nb\t", at(0), .trim), "a  \r\nb\t"), "a\r\nb")
        XCTAssertEqual(applied(TextEdits.tidy("a\n\n  \nb", at(0), .blank), "a\n\n  \nb"), "a\nb")
        XCTAssertEqual(applied(TextEdits.tidy("3\n2\n1", at(0, 3), .reverse), "3\n2\n1"), "2\n3\n1")
    }

    func testLettersAndDigitsChange() {
        XCTAssertEqual(applied(TextEdits.change("say hi\n", at(4, 2), .upper), "say hi\n"), "say HI\n")
        XCTAssertEqual(applied(TextEdits.change("say hi\r\nx", at(1), .capital), "say hi\r\nx"), "Say Hi\r\nx")
        XCTAssertEqual(selected(TextEdits.change("straße", at(0, 6), .upper), "straße"), "STRASSE")
        XCTAssertEqual(applied(TextEdits.change("مُحَمَّد", at(0), .plain), "مُحَمَّد"), "محمد")
        XCTAssertEqual(applied(TextEdits.change("سنة 2026", at(0), .arabicDigits), "سنة 2026"), "سنة ٢٠٢٦")
        XCTAssertEqual(applied(TextEdits.change("٢٠ و ۳", at(0), .westernDigits), "٢٠ و ۳"), "20 و 3")
        XCTAssertNil(TextEdits.change("سلام", at(0), .upper))
    }

    func testMarkdownMarksComeAndGo() {
        for mark in TextEdits.Mark.allCases {
            let text = "a كلمة b", on = TextEdits.mark(text as NSString, at(1, 6), mark), marked = applied(on, text)
            XCTAssertEqual(marked, "a " + mark.rawValue + "كلمة" + mark.rawValue + " b"); XCTAssertEqual(selected(on, text), "كلمة")
            XCTAssertEqual(applied(TextEdits.mark(marked as NSString, on.selection, mark), marked), text)
        }
        XCTAssertEqual(applied(TextEdits.mark("**a**", at(2, 1), .italic), "**a**"), "***a***")
        XCTAssertEqual(applied(TextEdits.mark("***a***", at(3, 1), .bold), "***a***"), "*a*")
        XCTAssertEqual(applied(TextEdits.mark("**a**", at(0, 5), .bold), "**a**"), "a")
        XCTAssertEqual(applied(TextEdits.prefix("a\nb", at(0, 3), .number), "a\nb"), "1. a\n2. b")
        XCTAssertEqual(applied(TextEdits.prefix("1. a\n2. b", at(0, 9), .bullet), "1. a\n2. b"), "- a\n- b")
        XCTAssertEqual(applied(TextEdits.prefix("- a\n- b", at(0, 7), .bullet), "- a\n- b"), "a\nb")
        XCTAssertEqual(applied(TextEdits.prefix("## عنوان", at(4), .heading(1)), "## عنوان"), "# عنوان")
        XCTAssertEqual(applied(TextEdits.link("سلام", at(0, 4)), "سلام"), "[سلام]()")
    }

    func testReturnGoesOnWithAList() {
        let windows = "- first\r\n- second"
        XCTAssertEqual(applied(TextEdits.newLine(windows as NSString, at(7), markdown: true), windows), "- first\r\n- \r\n- second")
        XCTAssertEqual(applied(TextEdits.newLine("a\r\nb", at(4), markdown: false), "a\r\nb"), "a\r\nb\r\n")
        func typed(_ text: String, markdown: Bool = true) -> String? { TextEdits.newLine(text as NSString, at(text.utf16.count), markdown: markdown).map { applied($0, text) } }
        XCTAssertEqual(typed("- a"), "- a\n- "); XCTAssertEqual(typed("  9. ب"), "  9. ب\n  10. "); XCTAssertEqual(typed("- [x] a"), "- [x] a\n- [ ] ")
        XCTAssertEqual(typed("- a\n- "), "- a\n"); XCTAssertNil(typed("# a")); XCTAssertNil(typed("a")); XCTAssertNil(typed("- a", markdown: false))
        XCTAssertEqual(typed("\tcode", markdown: false), "\tcode\n\t")
    }

    /// Random texts, edits and tools: the lines stay right without reading everything again, every tool can be undone, and
    /// those that only move lines lose no letter.
    func testRandomEditsKeepTextAndLinesRight() {
        var random = SplitMix(state: 0x7E47)
        let pieces = ["a", "Word ", "سلام", "مُ", " ", "\t", "\n", "\r\n", "\r", "\u{2029}", "\u{2028}", "😀", "👨‍👩‍👧", "١٢", "7", "- ", "# ", "**", "*", "`", "> ", "1. ", "- [ ] ", "שׁ", "é", "e\u{301}"]
        func words(_ most: Int) -> String { (0..<Int.random(in: 0...most, using: &random)).map { _ in pieces.randomElement(using: &random)! }.joined() }
        for round in 0..<4_000 {
            var units = Array(words(24).utf16), lines = TextLines(units)
            for _ in 0..<4 {
                // Between the halves of a Windows line ending too, never between those of an emoji.
                let ends = [Int.random(in: 0...units.count, using: &random), Int.random(in: 0...units.count, using: &random)].sorted().map { $0 < units.count && (0xDC00...0xDFFF).contains(units[$0]) ? $0 - 1 : $0 }
                let new = Array(words(5).utf16)
                units.replaceSubrange(ends[0]..<ends[1], with: new)
                lines.update(String(decoding: units, as: UTF16.self) as NSString, edited: at(ends[0], new.count), delta: new.count - (ends[1] - ends[0]))
                XCTAssertEqual(lines, TextLines(units), "round \(round)")
            }
            let text = String(decoding: units, as: UTF16.self) as NSString
            let whole = text as String, start = Int.random(in: 0...text.length, using: &random)
            for number in 1...lines.count where lines.range(number).length > 0 { XCTAssertEqual(lines.range(number), text.paragraphRange(for: at(lines.range(number).location))) }
            var selection = at(start, Int.random(in: 0...(text.length - start), using: &random))
            // The text view never selects half a letter.
            selection = selection.length > 0 ? text.rangeOfComposedCharacterSequences(for: selection) : at(start < text.length ? text.rangeOfComposedCharacterSequence(at: start).location : start)
            var edits: [(String, TextEdit?)] = [("duplicate", TextEdits.duplicate(text, selection)), ("delete", TextEdits.delete(text, selection)), ("link", TextEdits.link(text, selection)),
                                                ("indent", TextEdits.indent(text, selection, out: false)), ("outdent", TextEdits.indent(text, selection, out: true)), ("return", TextEdits.newLine(text, selection, markdown: true))]
            let moves = [TextEdits.move(text, selection, up: true), TextEdits.move(text, selection, up: false)]
            edits += moves.map { ("move", $0) }
            edits += TextEdits.Tidy.allCases.map { ($0.title, TextEdits.tidy(text, selection, $0)) }
            edits += TextEdits.Letters.allCases.map { ($0.title, TextEdits.change(text, selection, $0)) }
            edits += TextEdits.Mark.allCases.map { ($0.title, TextEdits.mark(text, selection, $0)) }
            edits += ([.heading(2)] + TextEdits.Prefix.lists).map { ($0.title, TextEdits.prefix(text, selection, $0)) }
            for (name, edit) in edits {
                guard let edit else { continue }
                XCTAssertLessThanOrEqual(NSMaxRange(edit.selection), text.length - edit.range.length + edit.replacement.utf16.count, "\(name): \(whole.debugDescription) \(selection) \(edit)")
                XCTAssertLessThanOrEqual(NSMaxRange(edit.range), text.length, name)
                let old = text.substring(with: edit.range), result = applied(edit, whole)
                XCTAssertFalse(result.unicodeScalars.contains("\u{FFFD}"), name + " broke a letter in round \(round)")
                var undone = Array(result.utf16)
                undone.replaceSubrange(edit.range.location..<edit.range.location + edit.replacement.utf16.count, with: Array(old.utf16))
                XCTAssertEqual(undone, units, name + " cannot be undone")
            }
            for move in moves { if let move { XCTAssertEqual(Array(move.replacement.utf16).sorted(), text.units(move.range).sorted(), "round \(round)") } }
        }
    }
    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }
}

#if canImport(UIKit)
/// The text view with a real file: what it shows never changes what is saved.
@MainActor final class TextCanvasTests: XCTestCase {
    private var root: URL!
    override func setUp() async throws { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func opened(_ text: String, name: String = "note.txt", look: TextLook = TextLook()) async throws -> (AppModel, TextDraft, TextDesk, TextCanvas) {
        let model = AppModel.testing(root); await model.start()
        _ = try await model.publicStore.save(Data(text.utf8), named: name, in: "Projects")
        model.openStandardFolder("Projects"); try await model.settled()
        let file = try await model.open(try XCTUnwrap(model.visible.first { $0.name == name }))
        model.presentPreview(file)
        let draft = TextDraft(file); await draft.load(model)
        let desk = TextDesk(draft), canvas = TextCanvas(desk, draft, DressedText(draft.text, TextStyle(look)))
        desk.canvas = canvas; canvas.frame = CGRect(x: 0, y: 0, width: 600, height: 400); canvas.layoutIfNeeded()
        return (model, draft, desk, canvas)
    }
    private func rightward(_ canvas: TextCanvas, _ place: Int) -> Bool {
        (canvas.view.textStorage.attribute(.paragraphStyle, at: place, effectiveRange: nil) as? NSParagraphStyle)?.baseWritingDirection == .rightToLeft
    }

    func testLooksAndToolsKeepEveryByte() async throws {
        let text = "Hello\r\nمَرْحَبًا ١٢٣\r\n\r\n😀 e\u{301} end"
        let (model, draft, desk, canvas) = try await opened(text)
        XCTAssertEqual(Array(canvas.view.textStorage.string.utf8), Array(text.utf8)); XCTAssertFalse(draft.unsaved)
        XCTAssertFalse(rightward(canvas, 0)); XCTAssertTrue(rightward(canvas, 8))
        var look = TextLook(); look.size = 30; look.font = .serif; look.ink = .red; look.page = .night; look.spacing = 1; look.numbers = true; look.wraps = false; look.direction = .right
        canvas.apply(look); canvas.layoutIfNeeded()
        XCTAssertTrue(rightward(canvas, 0)); XCTAssertFalse(draft.unsaved)
        XCTAssertEqual((canvas.view.typingAttributes[.font] as? UIFont)?.pointSize, 30, "what is typed next has the new size")
        canvas.view.selectedRange = NSRange(location: 8, length: 0)
        desk.duplicate()
        let twice = "Hello\r\nمَرْحَبًا ١٢٣\r\nمَرْحَبًا ١٢٣\r\n\r\n😀 e\u{301} end"
        XCTAssertEqual(Array(draft.text.utf8), Array(twice.utf8)); XCTAssertTrue(draft.unsaved)
        XCTAssertEqual(canvas.lines, TextLines(Array(twice.utf16)))
        try await Task.sleep(for: .milliseconds(50))
        desk.undo()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(Array(draft.text.utf8), Array(text.utf8)); XCTAssertFalse(draft.unsaved)
        desk.redo()
        try await Task.sleep(for: .milliseconds(50))
        draft.save(model); try await model.settled()
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(draft.file.url)), Data(twice.utf8)); XCTAssertFalse(draft.unsaved)
    }

    func testAChangedParagraphFollowsItsLanguage() async throws {
        let (_, draft, desk, canvas) = try await opened("one\n---\ntwo")
        canvas.view.selectedRange = NSRange(location: 0, length: 3)
        desk.insert("سلام")
        XCTAssertEqual(draft.text, "سلام\n---\ntwo")
        XCTAssertTrue(rightward(canvas, 0)); XCTAssertTrue(rightward(canvas, 5), "a line without letters goes along"); XCTAssertFalse(rightward(canvas, 9))
    }

    func testALongTextIsTakenOverBeforeItIsSaved() async throws {
        let (model, draft, desk, canvas) = try await opened(String(repeating: "0123456789\n", count: 30_000))
        canvas.view.selectedRange = NSRange(location: 0, length: 0)
        desk.insert("first ")
        XCTAssertTrue(draft.unsaved); XCTAssertTrue(draft.savable); XCTAssertNil(model.previewWorkspace.note)
        TextDraft.settleAll()
        XCTAssertEqual(model.previewWorkspace.note?.hasPrefix("first 0123"), true)
        desk.insert("then ")
        draft.save(model); try await model.settled()
        XCTAssertTrue(try String(contentsOf: XCTUnwrap(draft.file.url), encoding: .utf8).hasPrefix("first then 0123"))
        XCTAssertFalse(draft.unsaved)
    }

    func testMarksInAnotherOrderAreAChange() async throws {
        let (_, draft, _, _) = try await opened("ب\u{0651}\u{064E}")
        draft.text = "ب\u{064E}\u{0651}"
        XCTAssertTrue(draft.unsaved)
    }

    func testLookIsKeptAndReadsOldChoices() async throws {
        let name = "TextLook." + UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = TextLookStore(defaults: defaults)
        store.look.page = .paper; store.look.step(true)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(TextLookStore(defaults: defaults).look, store.look); XCTAssertEqual(store.look.size, 18)
        let odd = try JSONDecoder().decode(TextLook.self, from: Data(#"{"size":500,"page":"gone","ink":"red"}"#.utf8))
        XCTAssertEqual(odd.size, 72); XCTAssertEqual(odd.page, .system); XCTAssertEqual(odd.ink, .red)
    }

    func testMarkdownIsLaidOut() throws {
        let page = try MarkdownText("# عنوان\n\nHello **bold**\n\n1. one\n2. two\n\n- [x] done\n\n```\na\nb\n```\n", TextStyle(TextLook())).text
        XCTAssertEqual(page.string, "عنوان\nHello bold\n1.\tone\n2.\ttwo\n☑\tdone\na\u{2028}b")
        XCTAssertEqual((page.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.baseWritingDirection, .rightToLeft)
        XCTAssertEqual((page.attribute(.paragraphStyle, at: 7, effectiveRange: nil) as? NSParagraphStyle)?.baseWritingDirection, .leftToRight)
    }
}
#endif
