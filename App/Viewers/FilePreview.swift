import SwiftUI
import FileManagerCore

/// A document in its window: PDF, text, web page, archive or Office file.
struct FilePreview<Drag: View>: View, Equatable {
    /// Filling the screen, a window among others, or out of sight.
    enum Standing { case full, window, hidden }
    @EnvironmentObject private var model: AppModel
    let document: StageDocument
    let stage: MediaStage
    let standing: Standing
    let close: () -> Void
    /// Watches for the finger that moves the document.
    let drag: Drag
    private var file: OpenFile { document.file }
    @State private var draft: TextDraft
    @State private var finding = 0
    @State private var question: Confirmation?
    init(document: StageDocument, stage: MediaStage, standing: Standing, close: @escaping () -> Void, @ViewBuilder drag: () -> Drag) {
        self.document = document; self.stage = stage; self.standing = standing; self.close = close; self.drag = drag()
        _draft = State(initialValue: TextDraft(document.file))
    }

    /// The page is not drawn anew with every movement of its window.
    nonisolated static func == (a: Self, b: Self) -> Bool { a.document === b.document && a.standing == b.standing }

    var body: some View {
        NavigationStack {
            page
                .safeAreaInset(edge: .top, spacing: 0) { DocumentGrip(name: file.entry.displayedName) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .pageBackground(Design.color(file.kind))
                .background { drag.accessibilityHidden(true) }
                .appNavigationTitle(file.entry.displayedName) {
                    if standing == .full { DoneButton(action: close).disabled(draft.saving).accessibilityIdentifier("preview.done") }
                    else { IconButton("Close", symbol: "xmark", action: close).disabled(draft.saving).accessibilityIdentifier("document.close") }
                } items: { items }
                .navigationBarTitleDisplayMode(.inline)
        }
        .confirmation($question)
        .message("Not Saved", $draft.problem)
        .onChange(of: draft.clash) { _, clash in
            guard clash else { return }
            draft.clash = false
            question = Confirmation("Save your text as a copy?", message: "“" + file.entry.displayedName + "” was changed in another window or app while you were editing. A copy keeps both versions; nothing is overwritten.",
                                    action: "Save as a Copy", destructive: false) { draft.saveCopy(model) }
        }
        .onChange(of: document.asked) { _, _ in
            guard !draft.saving else { return }
            question = Confirmation("Discard your changes?", message: "What you typed in “" + file.entry.displayedName + "” was not saved.", action: "Discard Changes") { stage.close(document.id) }
        }
    }

    @ViewBuilder private var page: some View {
        switch file.kind {
        case .text: if long { LongTextPage(file: file, finding: finding) } else { TextPage(draft: draft, finding: finding) }
        case .pdf: PDFPage(file: file, finding: finding)
        case .html: WebPageFile(file: file)
        case .archive: ArchiveView(file: file)
        default: OfficePage(file: file)
        }
    }
    @ToolbarContentBuilder private var items: some ToolbarContent {
        if let note = file.entry.annotation?.note {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(file.entry.displayedName).font(.headline).lineLimit(1)
                    FileDescriptionLine(text: note)
                }
                .frame(maxWidth: 320)
            }
        }
        if file.kind == .text, !draft.locked, !long {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save") { draft.save(model) }.fontWeight(.semibold).keyboardShortcut("s").disabled(!draft.savable).accessibilityIdentifier("preview.save")
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if standing != .full {
                Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { stage.expand(document.id) }.accessibilityIdentifier("document.expand")
            }
            if file.kind == .pdf || file.kind == .text {
                Button("Find", systemImage: "magnifyingglass") { finding += 1 }.keyboardShortcut(standing == .full ? KeyboardShortcut("f") : nil).disabled(file.kind == .pdf ? large : !long && !draft.loaded).accessibilityIdentifier("preview.find")
            }
            Menu("More", systemImage: "ellipsis") {
                ShareOpenedFileButton(entry: file.entry)
                OpenWithMenu(file: file, player: document.id).disabled(draft.unsaved || draft.saving)
                Button("Get Info", systemImage: "info.circle") { model.sheet = .info([file.entry]) }
                DocumentPlaces(stage: stage, id: document.id)
            }
            .accessibilityIdentifier("preview.more")
        }
    }
    /// Too long to edit: read in parts.
    private var long: Bool { file.entry.size > Int64(TextDraft.limit) }
    /// Read page by page, without the system's search.
    private var large: Bool { file.reader.map { $0.size > SeekablePrivatePDF.nativePrivateLimit } ?? false }
}

/// Where a document can stand, as in a picture's menu.
private struct DocumentPlaces: View {
    @ObservedObject var stage: MediaStage
    let id: UUID
    var body: some View {
        let mode = stage.state.window(id)?.mode, docked = mode?.dock
        Section("Place") {
            if mode?.floating != true { Button("Float", systemImage: "pip") { stage.place(id, at: nil) } }
            ForEach(StageDockSide.allCases, id: \.self) { side in
                if docked != side, stage.offers(side, for: id) { Button(side.title, systemImage: side.symbol) { stage.place(id, at: side) } }
            }
            Button("Minimize", systemImage: "minus") { stage.shelve(id) }
        }
    }
}

/// Reads something of the open document and shows it, a wait or why it failed.
struct FileContents<Value: Sendable, Content: View>: View {
    @EnvironmentObject private var model: AppModel
    let file: OpenFile
    let read: @Sendable (OpenFile) async throws -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var value: Value?
    @State private var failure: String?
    @State private var attempt = 0
    var body: some View {
        if let value { content(value) }
        else if let failure { FailureState("Couldn’t Open the File", message: failure, file: file) { self.failure = nil; attempt += 1 } }
        else { LoadingState("Opening…").task(id: attempt) { await load() } }
    }
    private func load() async {
        let scope = ExplorerPresentationScope.current(model)
        do {
            if file.reader != nil, model.privateAlbumSession == nil { throw FMError.locked }
            if let refusal = file.refusal { throw FMError.unsupported(refusal) }
            let made = try await read(file)
            guard !Task.isCancelled, scope == ExplorerPresentationScope.current(model), model.holds(file) else { return }
            value = made
        } catch is CancellationError {} catch { if model.holds(file) { failure = FileJob.message(error) } }
    }
}

private struct PDFPage: View {
    let file: OpenFile
    let finding: Int
    @State private var pictures: PDFPagePictures
    init(file: OpenFile, finding: Int) { self.file = file; self.finding = finding; _pictures = State(initialValue: PDFPagePictures(file)) }
    var body: some View {
        FileContents(file: file, read: { try await PDFPresentation.open($0) }) { document in
            switch document {
            case .paged(let document): PrivatePDFReader(document: document, pictures: pictures)
            case .native(let opened): PDFReader(document: opened.document, pictures: pictures, contents: opened.contents, finding: finding)
            }
        }
    }
}

private struct WebPageFile: View {
    let file: OpenFile
    var body: some View {
        FileContents(file: file, read: { file in
            try await BackgroundWork.run { try OfflineHTML.prepare(file.data(limit: DeviceBudget.documentBytes)) }
        }) { OfflineHTML(page: $0).ignoresSafeArea(.container, edges: .bottom) }
    }
}

/// Office and other documents, drawn by Quick Look. It needs a file: for a private one that is a readable copy in
/// protected temporary storage, made only when asked for and gone with this view.
private struct OfficePage: View {
    @EnvironmentObject private var model: AppModel
    let file: OpenFile
    @State private var copy: ProtectedPreviewFile?
    @State private var making = false
    @State private var failure: String?
    @State private var task: Task<Void, Never>?
    var body: some View {
        if let url = file.url ?? copy?.url { QuickLookView(url: url).ignoresSafeArea(.container, edges: .bottom) }
        else if let failure { FailureState("Couldn’t Open the Preview", message: failure, file: file) { make() } }
        else if making { LoadingState("Preparing the preview…").onDisappear { if copy == nil { task?.cancel() } } }
        else {
            EmptyState("Preview Needs a Readable Copy", symbol: file.kind.symbol,
                       message: "iPadOS draws this kind of file from an ordinary file only. The copy lies in protected temporary storage and is removed when you close the preview or the library locks.") {
                Button("Open Preview", systemImage: "eye", action: make).primaryAction().accessibilityIdentifier("preview.system")
            }
        }
    }
    private func make() {
        guard !making, copy == nil, model.inVault, model.holds(file) else { return }
        let session = model.presentationID
        making = true; failure = nil
        task = Task {
            defer { making = false }
            do {
                let made = try await ProtectedPreviewFile.make(file)
                // Closed, locked or another file by now: letting go of the copy removes it.
                guard !Task.isCancelled, model.inVault, session == model.presentationID, model.holds(file) else { return }
                copy = made
            } catch is CancellationError {} catch { if model.holds(file) { failure = FileJob.message(error) } }
        }
    }
}
