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
    /// The browser, from anywhere in the app. A full-screen film goes on as a floating picture, and an open
    /// document (with its unsaved draft) waits in Files.
    func openBrowser() {
        guard !unlockPrompt else { return }
        if let id = stage.state.expanded?.id { stage.collapse(); stage.bringToFront(id) }
        if let id = stage.state.main?.id { stage.toPicture(id) }
        parkDocument()
        closePresented()
        if destination == .browser { if albumBrowserVisible { closeAlbums() } } else { show(.browser) }
    }
    /// Files again, as they were left, with the document that was open.
    func leaveBrowser() {
        closePresented()
        show(.files)
        returnToDocument()
    }
    func lockFromCorner() {
        guard inVault, !obscured else { return }
        lock()
        Haptics.thud()
    }

    private func closePresented() {
        sheet = nil; paletteShown = false; thumbnailCandidate = nil; descriptionCandidate = nil; playlistCandidate = nil
        operations.shown = false; pictureGroupsShown = false
    }
    private func parkDocument() {
        guard let file = opened else { return }
        parkedDocument = ParkedDocument(entry: file.entry, preview: previewWorkspace, library: inVault)
        closePreview()
    }
    private func returnToDocument() {
        guard let parked = parkedDocument else { return }
        parkedDocument = nil
        guard parked.library == inVault, opened == nil else { return }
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
                if let note = parked.preview.note {
                    do {
                        try await saveGeneratedData(Data(note.utf8), name: "Recovered " + parked.entry.name, source: parked.entry, session: privateAlbumSession)
                        notice = "“" + parked.entry.name + "” is no longer where it was. Your unsaved text was kept beside it as “Recovered " + parked.entry.name + "”."
                        await refresh()
                    } catch { parkedDocument = parked; notice = "“" + parked.entry.name + "” could not be opened again: " + FileJob.message(error) }
                }
            }
        }
    }
}
