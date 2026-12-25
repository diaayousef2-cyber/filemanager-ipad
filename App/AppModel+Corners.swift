import Foundation
import FileManagerCore

/// A document the browser button took from the screen: it is back when the owner returns to Files. Memory only.
struct ParkedDocument {
    var entry: ExplorerEntry
    var preview: PreviewWorkspace
    let library: Bool
}

/// What the two fixed corners do (DesignSystem/Corners.swift): the browser from anywhere, back to Files, and the lock.
extension AppModel {
    /// Closes the open panels first, as the corner button does: one with unsaved work asks.
    func leavePanels(then action: @escaping () -> Void) { corners.panels.leaveAll(then: action) }
    /// The browser, from anywhere in the app. A full-screen film goes on as a floating picture, and an open
    /// document (with its unsaved draft) waits in Files.
    func openBrowser() {
        guard !unlockPrompt else { return }
        stepPlayerAside()
        parkDocument()
        closePresented()
        if destination != .browser { show(.browser) }
    }
    /// Files again, as they were left, with the document that was open.
    func leaveBrowser() {
        closePresented()
        // For the next time. Emptied with everything else of the private library when it locks.
        if destination == .browser { for tab in activeBrowser.visibleTabs { activeBrowser.captureNow(tab) } }
        show(.files)
        returnToDocument()
    }
    func lockFromCorner() {
        guard inVault, !obscured else { return }
        lock()
        Haptics.thud()
    }

    private func closePresented() {
        sheet = nil; paletteShown = false; thumbnailCandidate = nil; descriptionCandidate = nil; playlistCandidate = nil; albumSheet = nil
        operationsShown = false; pictureGroupsShown = false
    }
    private func parkDocument() {
        guard let file = opened else { return }
        // Only one waits: what was typed in the one before it (opened over the browser) becomes a file.
        if let earlier = parkedDocument { center.rescue(earlier.preview, of: earlier.entry, from: self) }
        parkedDocument = ParkedDocument(entry: file.entry, preview: previewWorkspace, library: inVault)
        closePreview()
    }
    private func returnToDocument() {
        guard opened == nil, let parked = parkedDocument else { return }
        parkedDocument = nil
        guard parked.library == inVault else { return }
        let origin = fileInteractionSession
        Task {
            do {
                let file = try await open(parked.entry)
                guard origin == fileInteractionSession, opened == nil, destination != .browser else {
                    if let reader = file.reader { await vault.release(reader) }
                    if origin == fileInteractionSession { parkedDocument = parkedDocument ?? parked }
                    return
                }
                presentPreview(file, state: parked.preview)
            } catch {
                // A draft must not vanish with the file it was written for.
                guard origin == fileInteractionSession else { return }
                do { try await rescueDraft(parked.preview, of: parked.entry, because: "is no longer where it was") }
                catch { parkedDocument = parked; notice = "“" + parked.entry.name + "” could not be opened again: " + FileJob.message(error) }
            }
        }
    }
    /// Keeps text that was typed and not saved as a file of its own beside the original.
    func rescueDraft(_ draft: PreviewWorkspace, of entry: ExplorerEntry, because reason: String) async throws {
        guard let note = draft.note else { return }
        try await saveGeneratedData(Data(note.utf8), name: "Recovered " + entry.name, source: entry, session: privateAlbumSession)
        notice = "“" + entry.name + "” " + reason + ". Your unsaved text was kept beside it as “Recovered " + entry.name + "”."
        await refresh()
    }
}
