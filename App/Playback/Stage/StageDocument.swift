import SwiftUI
import FileManagerCore

/// An open document (PDF, text, web page, archive, Office file) as a window of the stage: full screen, floating, docked or on the
/// shelf, like a picture. `id` is its window's. What was typed in it waits in `workspace`, which outlives its view.
@MainActor @Observable final class StageDocument: Identifiable {
    let id: UUID
    /// The same document under another name is another `OpenFile`: its view starts anew, with what was typed.
    var file: OpenFile
    @ObservationIgnored var workspace: PreviewWorkspace
    /// Where in the window it was opened from: it grows out of there and goes back to it.
    @ObservationIgnored let origin: UnitPoint?
    /// Counts the times it was asked to close while something typed was not saved.
    var asked = 0

    init(id: UUID = UUID(), file: OpenFile, workspace: PreviewWorkspace, origin: UnitPoint? = nil) {
        self.id = id; self.file = file; self.workspace = workspace; self.origin = origin
    }
    var name: String { file.entry.displayedName }
}

struct StageDocumentSnapshot: Codable {
    var id: UUID
    var source: UUID
    var openedAs: String?
    var preview: PreviewWorkspace
}

extension AppModel {
    /// Still open in this window.
    func holds(_ file: OpenFile) -> Bool { stage.document(of: file) != nil }
}

extension MediaStage {
    /// The document that fills the screen now.
    var front: StageDocument? { (state.expanded ?? state.main).flatMap { documents[$0.id] } }
    /// Tells the app, whose views follow it.
    func noteFront() {
        let front = front
        // The corners stand over a document, whatever a film did with its bars before.
        if front != nil, !live.controlsVisible { live.keepControls() }
        if app?.front !== front { app?.front = front }
    }
    func document(of file: OpenFile) -> StageDocument? { documents.values.first { $0.file.id == file.id } }

    // MARK: Opening and closing

    /// Shows a document full screen. What was opened full screen from its place goes back there, a film goes on as a picture; another document gives its place, and what was typed in it
    /// becomes a file.
    func openDocument(_ file: OpenFile, workspace: PreviewWorkspace, from origin: UnitPoint?) {
        let document = StageDocument(file: file, workspace: workspace, origin: origin)
        if let main = state.main { if documents[main.id] == nil { toPicture(main.id) } else { retireDocument(main.id) } }
        documents[document.id] = document
        apply { $0.openMain(document.id) }
        live.showControls()
        // Keys go to it, not to a field or list left under it.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    /// A film opens: the document in its way waits on the shelf.
    func shelveDocument(in state: inout StageState) {
        guard let main = state.main, documents[main.id] != nil else { return }
        state.toPicture(main.id); state.minimize(main.id)
    }

    /// Asked for by the owner. - Returns: false when something typed is asked about first.
    func leave(_ id: UUID) -> Bool {
        guard let document = documents[id] else { close(id); return true }
        TextDraft.settleAll()
        guard document.workspace.note != nil else { close(id); return true }
        // The question belongs to its page.
        if state.window(id)?.mode.minimized == true { restore(id) }
        document.asked += 1
        return false
    }
    func closeDocument(_ id: UUID) {
        guard let document = documents[id] else { return }
        if preview.state?.window(id) != nil { preview.clear() }
        apply { $0.close(id) }
        documents[id] = nil
        revoke(document.file)
    }
    /// Closed without being asked: what was typed in it becomes a file beside it.
    func retireDocument(_ id: UUID) {
        guard let document = documents[id], let app else { return }
        TextDraft.settleAll()
        app.center.rescue(document.workspace, of: document.file.entry, from: app)
        closeDocument(id)
    }

    /// Every document of this window, also of My Files waiting behind the private library.
    var everyDocument: [StageDocument] { Array(documents.values) + Array((away?.documents ?? [:]).values) }
    /// The full-screen one of My Files behind the private library.
    var awayFront: StageDocument? {
        guard let away else { return nil }
        return (away.windows.first { $0.mode.expanded } ?? away.windows.first { $0.mode == .main }).flatMap { away.documents[$0.id] }
    }
    /// One that waits behind the private library has lost its file.
    func dropAway(_ id: UUID) {
        guard let app, let document = away?.documents.removeValue(forKey: id) else { return }
        away?.windows.removeAll { $0.id == id }
        app.center.rescue(document.workspace, of: document.file.entry, from: app)
    }

    // MARK: Places

    func shelve(_ id: UUID) {
        apply { state in
            if state.expanded?.id != id { state.toPicture(id) }
            state.minimize(id)
        }
    }

    /// A full-screen document leaves for a side or floats; one that has a place already goes to another.
    func place(_ id: UUID, at side: StageDockSide?) {
        guard let window = state.window(id) else { return }
        let middle = StageRect(x: 0.25, y: 0.2, width: 0.5, height: 0.6)
        guard window.mode == .main || window.mode.expanded else {
            if let side { dock(id, side: side) } else { float(id, frame: middle) }
            return
        }
        func out(_ state: inout StageState) { if state.expanded?.id == id { state.collapse(); state.float(id, frame: middle) } else { state.toPicture(id, frame: middle) } }
        guard let side else { apply(out); return }
        var next = state
        out(&next)
        let taken = edge(side).flatMap { replacement(at: $0, for: id, in: next) }
        snap(id, taken.map { .over($0) } ?? .place(.dock(side, Int.max)), first: out)
    }

    // MARK: Sealed with the private library

    func documentSnapshots() -> [StageDocumentSnapshot] {
        // The full-screen one is what the library opens with again.
        let front = front
        return documents.values.compactMap { document in
            guard document !== front, let source = document.file.entry.vaultID else { return nil }
            return StageDocumentSnapshot(id: document.id, source: source, openedAs: document.file.openedAs?.rawValue, preview: document.workspace)
        }
    }
    /// Opens sealed documents where they were. - Returns: the ones that could not be.
    func restoreDocuments(_ snapshot: MediaStageSnapshot, isCurrent: () -> Bool) async -> [StageDocumentSnapshot] {
        guard let app, let saved = snapshot.documents, !saved.isEmpty else { return [] }
        let origin = app.fileInteractionSession
        var lost: [StageDocumentSnapshot] = [], found: [UUID: StageDocument] = [:]
        for document in saved {
            let kind = document.openedAs.flatMap(FileKind.init(rawValue:))
            guard isCurrent(), origin == app.fileInteractionSession, documents[document.id] == nil, found[document.id] == nil, snapshot.windows.contains(where: { $0.id == document.id }),
                  await vault.isVisible(document.source), let item = try? await vault.item(document.source), !item.folder, !(kind ?? item.kind).media,
                  let file = try? await app.open(AppModel.entry(item), as: kind) else { lost.append(document); continue }
            found[document.id] = StageDocument(id: document.id, file: file, workspace: document.preview)
        }
        guard isCurrent(), origin == app.fileInteractionSession else { found.values.forEach { revoke($0.file) }; return saved }
        var next = state
        let adopted = next.adopt(snapshot.windows.filter { found[$0.id] != nil })
        for (id, document) in found {
            if adopted.contains(id) { documents[id] = document; continue }
            revoke(document.file)
            if let one = saved.first(where: { $0.id == id }) { lost.append(one) }
        }
        withAnimation(nil) { state = next }
        return lost
    }
}
