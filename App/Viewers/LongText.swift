import FileManagerCore
import SwiftUI
import UIKit

/// A text file too long to edit here (`TextDraft.limit`): a part at a time, to read, search and copy from.
struct LongTextPage: View {
    @EnvironmentObject private var model: AppModel
    let file: OpenFile
    /// Counts the requests to search.
    let finding: Int
    @State private var pages: TextPages?
    @State private var page = 1
    @State private var shown: (page: Int, text: String)?
    @State private var failure: String?
    @State private var attempt = 0
    private let store = TextLookStore.shared
    private struct Request: Equatable { let page: Int, attempt: Int }

    var body: some View {
        ZStack {
            if let failure { FailureState("Couldn’t Open the Text", message: failure, file: file) { self.failure = nil; attempt += 1 } }
            else if let shown {
                // The part before stays until the next one is read.
                LongTextView(text: shown.text, part: shown.page, finding: finding, look: store.look).ignoresSafeArea(.container, edges: .bottom)
                    .background { if let color = store.look.page.color { Color(uiColor: color).ignoresSafeArea() } }
                    .safeAreaInset(edge: .top, spacing: 0) {
                        NoticeBanner("Only to read", detail: Format.bytes(file.entry.size) + " is too long to edit here, so it is shown in parts. Find looks through the part on screen.", symbol: "book.fill").padding(Design.Space.s)
                    }
            } else { LoadingState("Opening…") }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let pages, pages.count > 1 { PageBar(page: $page, count: pages.count) { TextLookButton() } }
        }
        .task(id: Request(page: page, attempt: attempt)) { await read() }
    }
    private func read() async {
        let file = file, wanted = page, known = pages, scope = ExplorerPresentationScope.current(model)
        do {
            if file.reader != nil, model.privateAlbumSession == nil { throw FMError.locked }
            if let refusal = file.refusal ?? (file.forced && file.look?.text == false ? "This file holds no text." : nil) { throw FMError.unsupported(refusal) }
            let (made, text) = try await BackgroundWork.run {
                let source = try FileBytes(file)
                let pages = try known ?? TextPages(bytes: source.size, head: source.read(0, 4_096))
                try Task.checkCancellation()
                let window = pages.window(wanted), bytes = try source.read(window.offset, window.count)
                // It became shorter while it was open: its parts are elsewhere now.
                guard bytes.count == window.count else { throw FMError.conflict }
                return (pages, pages.text(wanted, bytes))
            }
            guard !Task.isCancelled, scope == .current(model), model.opened?.id == file.id else { return }
            pages = made; shown = (wanted, text)
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, model.opened?.id == file.id else { return }
            pages = nil; shown = nil; page = 1; failure = FileJob.message(error)
        }
    }
}

/// UIKit's text view lays out only what is seen, which SwiftUI's `Text` does not.
private struct LongTextView: UIViewRepresentable {
    let text: String
    let part: Int
    let finding: Int
    let look: TextLook
    final class Coordinator { var part = 0, look: TextLook?, finding: Int; init(_ finding: Int) { self.finding = finding } }
    func makeCoordinator() -> Coordinator { Coordinator(finding) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false; view.isFindInteractionEnabled = true; view.alwaysBounceVertical = true
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: Design.Space.s, left: Design.Space.m, bottom: Design.Space.l, right: Design.Space.m)
        view.accessibilityIdentifier = "text.long"
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        view.overrideUserInterfaceStyle = look.page.style
        // A part is half a megabyte at most, small enough to dress here.
        let dressed = coordinator.part != part || coordinator.look != look ? DressedText(text, TextStyle(look)).text : nil
        coordinator.look = look
        if coordinator.part == part, let dressed { view.textStorage.setAttributedString(dressed) }
        if coordinator.part != part, let dressed {
            let first = coordinator.part == 0
            coordinator.part = part
            let show = { view.textStorage.setAttributedString(dressed); view.contentOffset = CGPoint(x: 0, y: -view.adjustedContentInset.top) }
            if first { show() } else { UIView.transition(with: view, duration: Design.Motion.fadeDuration, options: [.transitionCrossDissolve, .allowUserInteraction], animations: show) }
        }
        if coordinator.finding != finding { coordinator.finding = finding; view.findInteraction?.presentFindNavigator(showingReplace: false) }
    }
}
