import Foundation
import FileManagerCore

/// A document the browser button took from the screen: it is back when the owner returns to Files. Memory only.
struct ParkedDocument {
    let id = UUID()
    var entry: ExplorerEntry
    var preview: PreviewWorkspace
    let library: Bool
    /// Shown as something else than its name says.
    var openedAs: FileKind?
}

/// What the two fixed corners do (DesignSystem/Corners.swift): the browser from anywhere, back to Files, and the lock.
extension AppModel {
    /// Closes the open panels first, as the corner button does: one with unsaved work asks.
    func leavePanels(then action: @escaping () -> Void) { corners.panels.leaveAll(then: action) }
    /// The browser, from anywhere in the app. A full-screen film goes on as a floating picture, and an open
    /// document (with its unsaved draft) waits in Files.
    func openBrowser() {
        guard !windowClosed, !unlockPrompt else { return }
        stepPlayerAside()
        parkDocument()
        closePresented()
        if destination != .browser { show(.browser) }
    }
    /// Files again, as they were left, with the document that was open.
    func leaveBrowser() {
        guard !windowClosed else { return }
        closePresented()
        // For the next time. Emptied with everything else of the private library when it locks.
        if showsBrowser { for tab in activeBrowser.visibleTabs { activeBrowser.captureNow(tab) } }
        // Beside the browser Files are open already, and stay where they are.
        if beside != nil { useBeside(.files) } else { show(.files) }
        returnToDocument()
    }
    func lockFromCorner() {
        guard inVault, !obscured else { return }
        lock()
        Haptics.thud()
    }

    func closePresented() {
        sheet = nil; paletteShown = false; thumbnailCandidate = nil; descriptionCandidate = nil; playlistCandidate = nil; albumSheet = nil
        operationsShown = false; pictureGroupsShown = false
    }
    private func parkDocument() {
        guard let file = opened else { return }
        // Only one waits: what was typed in the one before it (opened over the browser) becomes a file.
        if let earlier = parkedDocument { center.rescue(earlier.preview, of: earlier.entry, from: self) }
        TextDraft.settleAll()
        parkedDocument = ParkedDocument(entry: file.entry, preview: previewWorkspace, library: inVault, openedAs: file.openedAs)
        closePreview()
    }
    /// The parked slot owns its unsaved text until the editor is actually restored.
    /// A lock, close, rename or deletion can happen at any suspension point below.
    func returnToDocument() {
        guard !windowClosed, !unlockPrompt, !settingsShown, opened == nil, destination != .browser,
              let parked = parkedDocument, parked.library == inVault else { return }
        let origin = fileInteractionSession, request = navigationRequest, document = parked.id
        Task {
            @MainActor func current() -> ParkedDocument? {
                guard !windowClosed, origin == fileInteractionSession, request == navigationRequest,
                      opened == nil, destination != .browser, !settingsShown, !unlockPrompt,
                      let waiting = parkedDocument, waiting.id == document else { return nil }
                return waiting
            }
            // It may have moved, locked or closed even before this task started.
            guard let entry = current()?.entry, let kind = current().map(\.openedAs) else { return }
            do {
                let file = try await open(entry, as: kind)
                if let latest = current(), latest.entry == entry {
                    parkedDocument = nil
                    presentPreview(file, state: latest.preview)
                } else {
                    if let reader = file.reader { await vault.release(reader) }
                    // A rename arrived while opening. Keep the current owner and use the new path.
                    if let latest = current(), latest.entry != entry { returnToDocument() }
                }
            } catch {
                guard let latest = current() else { return }
                if latest.entry != entry { returnToDocument(); return }
                // The original is gone or changed. Transfer custody before clearing the slot;
                // AppCenter preserves failed rescues for retry, and lock waits for the transfer.
                center.rescue(latest.preview, of: latest.entry, from: self)
                parkedDocument = nil
                if latest.preview.note == nil { notice = "“" + latest.entry.name + "” could not be opened again: " + FileJob.message(error) }
            }
        }
    }
}
