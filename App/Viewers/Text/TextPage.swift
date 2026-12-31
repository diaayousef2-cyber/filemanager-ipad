import SwiftUI
import FileManagerCore

/// A text file to read and edit, with its tools in a bar below that rises with the keyboard.
struct TextPage: View {
    @EnvironmentObject private var model: AppModel
    let draft: TextDraft
    /// Counts the requests to search.
    let finding: Int
    var body: some View {
        if draft.loaded { TextWorkspace(draft: draft, finding: finding) }
        else if let failure = draft.failure { FailureState("Couldn’t Open the Text", message: failure, file: draft.file) { Task { await draft.load(model) } } }
        else { LoadingState("Opening…").task { await draft.load(model) } }
    }
}

private struct TextWorkspace: View {
    let draft: TextDraft
    let finding: Int
    @State private var desk: TextDesk
    @State private var ready: DressedText?
    /// Markdown as it will look.
    @State private var reading = false
    @State private var line = ""
    private let store = TextLookStore.shared

    init(draft: TextDraft, finding: Int) { self.draft = draft; self.finding = finding; _desk = State(initialValue: TextDesk(draft)) }
    private var editable: Bool { !draft.locked }

    var body: some View {
        GeometryReader { space in
            ZStack {
                if let ready {
                    // Stays under the preview, with its cursor and its Undo.
                    TextCanvasView(desk: desk, draft: draft, ready: ready, look: store.look, insets: space.safeAreaInsets)
                        .opacity(reading ? 0 : 1).allowsHitTesting(!reading).accessibilityHidden(reading)
                    if reading { MarkdownPage(text: draft.text, edits: draft.edits, look: store.look, insets: space.safeAreaInsets, finding: finding).transition(.opacity) }
                } else { LoadingState("Opening…") }
            }
            .ignoresSafeArea()
        }
        .background { if let color = store.look.page.color { Color(uiColor: color).ignoresSafeArea() } }
        .motion(Design.Motion.fade, value: store.look.page)
        .overlay { sizeSign }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let encoding = draft.encoding, !draft.file.entry.inTrash {
                NoticeBanner("Read as " + encoding, detail: editable ? "Saving writes the file as UTF-8, which every current app reads." : "Only to read: its name says that it is no text.").padding(Design.Space.s)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { if ready != nil { TextBar(desk: desk, editable: editable, reading: $reading) } }
        .motion(Design.Motion.fade, value: reading)
        .task { await prepare() }
        .onChange(of: finding) { _, _ in if !reading { desk.find(replacing: false) } }
        .onChange(of: reading) { _, now in if now { desk.hideKeyboard(); draft.settle() } }
        // Before the app is left, what was typed is where it is kept from.
        .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { _ in draft.settle() }
        .alert("Go to Line", isPresented: $desk.asking) {
            let chosen = TextLines.number(line, count: desk.lineCount)
            TextField("1–\(desk.lineCount)", text: $line).keyboardType(.numberPad)
            Button("Go") { if let chosen { desk.canvas?.show(line: chosen) } }.disabled(chosen == nil)
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: desk.asking) { _, now in if now { line = "" } }
    }
    private func prepare() async {
        guard ready == nil else { return }
        let text = draft.text, style = TextStyle(store.look)
        guard let made = try? await BackgroundWork.run({ DressedText(text, style) }), !Task.isCancelled else { return }
        ready = made; desk.recount()
    }
    /// The size while two fingers change it.
    private var sizeSign: some View {
        ZStack {
            if let size = desk.sizing {
                RollingText("\(Int(size)) pt", value: size).font(Design.Typography.figure).padding(.horizontal, Design.Space.xl).padding(.vertical, Design.Space.m)
                    .floatingGlass().arrives(scale: 0.8)
            }
        }
        .motion(Design.Motion.quick, value: desk.sizing == nil).allowsHitTesting(false)
    }
}

/// Undo, the look, what the text counts and everything else in one menu; while typing also the keys a screen keyboard
/// lacks.
private struct TextBar: View {
    @Bindable var desk: TextDesk
    let editable: Bool
    @Binding var reading: Bool
    var body: some View {
        ViewThatFits(in: .horizontal) {
            FloatingBar { tools(wide: true) }.fixedSize(horizontal: true, vertical: false)
            FloatingBar { tools(wide: false) }.fixedSize(horizontal: true, vertical: false)
        }
        .padding(Design.Space.s).frame(maxWidth: .infinity)
        .motion(Design.Motion.quick, value: desk.typing).motion(Design.Motion.quick, value: reading)
    }
    @ViewBuilder private func tools(wide: Bool) -> some View {
        if editable, !reading {
            IconButton("Undo", symbol: "arrow.uturn.backward") { desk.undo() }.disabled(!desk.canUndo).accessibilityIdentifier("text.undo")
            IconButton("Redo", symbol: "arrow.uturn.forward") { desk.redo() }.disabled(!desk.canRedo).accessibilityIdentifier("text.redo")
            if desk.typing {
                if wide { IconButton("Tab", symbol: "arrow.right.to.line") { desk.tab() } }
                if wide || !desk.markdown { TextDirectionMenu() }
            }
            if desk.markdown { MarkdownMenu(desk: desk) }
        }
        TextLookButton(desk: desk)
        if wide, !reading { TextCountButton(desk: desk) }
        if desk.markdown {
            IconButton(reading ? "Edit" : "Preview", symbol: reading ? "pencil" : "eye", tint: reading ? Design.accent : nil) { Haptics.select(); reading.toggle() }.accessibilityIdentifier("text.preview")
        }
        if !reading {
            TextToolsMenu(desk: desk, editable: editable)
            if desk.typing { IconButton("Hide Keyboard", symbol: "keyboard.chevron.compact.down") { desk.hideKeyboard() }.accessibilityIdentifier("text.hideKeyboard") }
        }
    }
}

private struct TextCountButton: View {
    let desk: TextDesk
    @State private var shown = false
    var body: some View {
        let count = desk.picked ?? desk.count
        Button { shown = true } label: {
            RollingText(count.map { Format.count($0.words, "word") } ?? "…", value: Double(count?.words ?? 0))
                .font(.callout.weight(.semibold)).foregroundStyle(desk.picked == nil ? Color.primary : Design.accent).lineLimit(1)
                .padding(.horizontal, Design.Space.s).frame(minHeight: Design.Size.touch).contentShape(Rectangle())
        }
        .buttonStyle(.press).accessibilityHint("Shows words, characters and lines.").accessibilityIdentifier("text.count")
        .popover(isPresented: $shown) {
            VStack(alignment: .leading, spacing: Design.Space.l) {
                if let picked = desk.picked { counts("Selection", picked) }
                if let count = desk.count { counts("Whole Text", count) }
            }
            .padding(Design.Space.l).frame(minWidth: 240).presentationCompactAdaptation(.popover)
        }
    }
    private func counts(_ title: String, _ count: TextCount) -> some View {
        VStack(alignment: .leading, spacing: Design.Space.s) {
            CardHeading(title, symbol: "number")
            ForEach([("Words", count.words), ("Characters", count.characters), ("Lines", count.lines)], id: \.0) { name, value in
                HStack { Text(name); Spacer(minLength: Design.Space.xl); RollingText(value).foregroundStyle(.secondary) }.accessibilityElement(children: .combine)
            }
        }
    }
}

private struct TextDirectionMenu: View {
    @Bindable private var store = TextLookStore.shared
    var body: some View {
        Menu {
            Picker("Direction", selection: $store.look.direction) { ForEach(TextLook.Direction.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol) } }
            Picker("Alignment", selection: $store.look.alignment) { ForEach(TextLook.Alignment.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol) } }
        } label: { IconLabel(symbol: store.look.direction == .right ? "text.alignright" : "text.alignleft") }
            .buttonStyle(.press).accessibilityLabel("Direction and Alignment").accessibilityIdentifier("text.direction")
    }
}

private struct MarkdownMenu: View {
    let desk: TextDesk
    var body: some View {
        Menu {
            ControlGroup { ForEach(TextEdits.Mark.allCases) { mark in Button(mark.title, systemImage: mark.symbol) { desk.mark(mark) } } }
            Section { ForEach(1...3, id: \.self) { level in Button("Heading \(level)") { desk.prefix(.heading(level)) } } }
            Section { ForEach(TextEdits.Prefix.lists) { list in Button(list.title, systemImage: list.symbol) { desk.prefix(list) } } }
            Button("Link", systemImage: "link") { desk.link() }
        } label: { IconLabel(symbol: "bold.italic.underline") }
            .menuOrder(.fixed).buttonStyle(.press).accessibilityLabel("Markdown Format").accessibilityIdentifier("text.markdown")
    }
}

private struct TextToolsMenu: View {
    let desk: TextDesk
    let editable: Bool
    var body: some View {
        Menu {
            Section {
                if editable { Button("Find and Replace", systemImage: "text.magnifyingglass") { desk.find(replacing: true) } }
                Button("Go to Line…", systemImage: "arrow.down.to.line") { desk.asking = true }
            }
            if editable {
                Section {
                    Menu("Lines", systemImage: "text.alignleft") {
                        Button("Duplicate", systemImage: "plus.square.on.square") { desk.duplicate() }
                        Button("Move Up", systemImage: "arrow.up") { desk.move(up: true) }
                        Button("Move Down", systemImage: "arrow.down") { desk.move(up: false) }
                        Button("Indent", systemImage: "increase.indent") { desk.indent(out: false) }
                        Button("Outdent", systemImage: "decrease.indent") { desk.indent(out: true) }
                        Button("Delete", systemImage: "trash", role: .destructive) { desk.deleteLine() }
                    }
                    Menu("Letter Case", systemImage: "textformat") { ForEach(TextEdits.Letters.cases) { kind in Button(kind.title) { desk.change(kind) } } }
                    Menu("Arabic", systemImage: "character.book.closed") { ForEach(TextEdits.Letters.arabic) { kind in Button(kind.title) { desk.change(kind) } } }
                    Menu("Tidy Up", systemImage: "wand.and.stars") { ForEach(TextEdits.Tidy.allCases) { kind in Button(kind.title) { desk.tidy(kind) } } }
                    Menu("Insert", systemImage: "calendar") {
                        Button("Date") { desk.insertDate(date: true, time: false) }
                        Button("Time") { desk.insertDate(date: false, time: true) }
                        Button("Date and Time") { desk.insertDate(date: true, time: true) }
                    }
                }
            }
            Section {
                Button("Select All", systemImage: "selection.pin.in.out") { desk.selectAll() }
                Button("Copy All", systemImage: "doc.on.doc") { desk.copyAll() }
                Button("Print…", systemImage: "printer") { desk.print() }
            }
        } label: { IconLabel(symbol: "ellipsis") }
            .menuOrder(.fixed).buttonStyle(.press).accessibilityLabel("Text Tools").accessibilityIdentifier("text.tools")
    }
}
