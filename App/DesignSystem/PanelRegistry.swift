import Observation
import Foundation

/// The panels on screen, outermost first, so the browser corner can close them all and ask about unsaved work.
@MainActor final class PanelRegistry {
    struct Panel {
        let id: UUID
        var unsaved: Bool
        /// Shows the panel's own question; it leaves and calls back if the answer is to discard.
        let ask: (@escaping () -> Void) -> Void
        let leave: () -> Void
    }
    private var panels: [Panel] = []
    var isEmpty: Bool { panels.isEmpty }

    func opened(_ panel: Panel) { panels.removeAll { $0.id == panel.id }; panels.append(panel) }
    func closed(_ id: UUID) { panels.removeAll { $0.id == id } }
    func changed(_ id: UUID, unsaved: Bool) { if let index = panels.firstIndex(where: { $0.id == id }) { panels[index].unsaved = unsaved } }

    func leaveAll(then action: @escaping () -> Void) {
        if let panel = panels.last(where: \.unsaved) {
            // One answer per panel with unsaved work, from the top down.
            panel.ask { [weak self] in self?.changed(panel.id, unsaved: false); self?.leaveAll(then: action) }
            return
        }
        // Closing the outermost closes everything on it.
        let outermost = panels.first
        panels = []
        outermost?.leave()
        action()
    }
}

/// The pushed pages now on screen, from the first to the one in front. ⌘[ leaves the last. Buttons in the bars cannot hold that
/// key themselves: a page that was left goes on holding it.
@MainActor @Observable final class PageStack {
    private var pages: [(id: UUID, leave: () -> Void)] = []
    var isEmpty: Bool { pages.isEmpty }
    func shown(_ id: UUID, leave: @escaping () -> Void) { pages.removeAll { $0.id == id }; pages.append((id, leave)) }
    func gone(_ id: UUID) { if pages.contains(where: { $0.id == id }) { pages.removeAll { $0.id == id } } }
    /// False when there was no page to leave.
    func back() -> Bool { pages.last.map { $0.leave(); return true } ?? false }
}
