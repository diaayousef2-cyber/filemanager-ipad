import SwiftUI
import FileManagerCore

/// What a new window is to show. It stays in memory: iPadOS is told only that a window is wanted, never what for.
enum WindowRequest {
    /// A folder or album, as the way to it.
    case place(ExplorerLocation)
    /// A file, with the folder it is opened from.
    case file(ExplorerEntry, ExplorerLocation)
    case tab(UUID, incognito: Bool)
}

struct AwaitedWindow {
    let id = UUID()
    let request: WindowRequest
    weak var asker: AppModel?
    /// The library's session, when the window is to show the private library.
    let session: UUID?
    var secret: Bool { session != nil }
}

/// Opening windows, giving each its model, remembering and closing them.
extension AppCenter {
    /// The system lets this app have several windows. Asked every time; LiveContainer's host may refuse one all the same.
    static var severalWindows: Bool { UIApplication.shared.supportsMultipleScenes }
    var bookURL: URL { support.appendingPathComponent("Windows.json") }

    // MARK: Asking for a window

    func openWindow(_ request: WindowRequest, from asker: AppModel) {
        guard Self.severalWindows, awaited == nil, !asker.windowClosed, !asker.unlockPrompt, !asker.obscured else { return }
        let wanted = AwaitedWindow(request: request, asker: asker, session: asker.inVault ? asker.privateAlbumSession : nil)
        guard wanted.secret == asker.inVault else { return }
        awaited = wanted
        // Capture pre-existing sessions before asking iPadOS for another one.
        knownSessions.formUnion(UIApplication.shared.openSessions.map(\.persistentIdentifier))
        let options = UIWindowScene.ActivationRequestOptions()
        options.requestingScene = asker.scene
        // No activity goes with it: iPadOS would keep it.
        let activation = UISceneSessionActivationRequest(role: .windowApplication, userActivity: nil, options: options)
        UIApplication.shared.activateSceneSession(for: activation) { [weak self] _ in
            Task { @MainActor in self?.refused(wanted.id) }
        }
        Task { [weak self] in
            // Neither a window nor an answer: that is a refusal too.
            try? await Task.sleep(for: .seconds(8))
            self?.refused(wanted.id)
        }
    }
    private func refused(_ id: UUID) {
        guard let wanted = awaited, wanted.id == id else { return }
        awaited = nil
        wanted.asker?.showToast("iPadOS did not open another window. Everything stays in this one.", symbol: "exclamationmark.triangle")
    }

    // MARK: A window appears

    /// The model for a new window: the first one the app made, or another one.
    func freshWindow() -> AppModel {
        if let first = openWindows.first(where: { !$0.taken }) { first.taken = true; return first }
        let window = AppModel(center: self)
        window.taken = true
        return window
    }

    /// The window's scene is known: the state it had before iPadOS took its scene away, or `window` for good.
    func seat(_ window: AppModel, in scene: UIWindowScene) -> AppModel {
        let name = scene.session.persistentIdentifier
        if knownSessions.isEmpty, awaited == nil { knownSessions = Set(UIApplication.shared.openSessions.map(\.persistentIdentifier)) }
        if let known = seated[name], !known.windowClosed {
            guard known !== window else { return window }
            known.scene = scene
            presence.set(scene.activationState == .background ? .background : .active, for: known.windowID)
            presence.remove(window.windowID)
            window.windowClosed = true
            return known
        }
        window.scene = scene
        let old = window.windowID
        let isNew = !knownSessions.contains(name)
        knownSessions.insert(name)
        if let record = book[name] {
            window.windowID = record.window; window.leads = record.leads
            window.arrival = .back(record.place)
        }
        if isNew, let wanted = awaited {
            awaited = nil
            window.arrival = .asked(wanted)
        }
        presence.remove(old)
        presence.set(scene.activationState == .background ? .background : .active, for: window.windowID)
        seated[name] = window
        return window
    }

    // MARK: Remembering

    /// How many windows there are, those iPadOS has put away included.
    private func windowCount(_ sessions: Set<String>) -> Int {
        Set(seated.filter { !$0.value.windowClosed }.keys).union(book.records.map(\.session).filter(sessions.contains)).count
    }

    /// Writes where the windows are, only when they are several and something changed. Of a window with the private
    /// library it holds the public place behind it, as if the library had never been opened.
    func rememberWindows() {
        guard watching else { return }
        var next = book
        let sessions = Set(UIApplication.shared.openSessions.map(\.persistentIdentifier))
        next.keep(sessions.union(seated.keys))
        if WindowBook.remembers(windows: windowCount(sessions)) {
            for (name, window) in seated where !window.windowClosed && !window.arriving {
                next.note(WindowRecord(session: name, window: window.windowID, place: window.placeToRemember, leads: leadingWindow == nil ? window.leads : window === leadingWindow))
            }
        } else { next = WindowBook() }
        guard next != book else { return }
        do {
            try next.write(bookURL)
            book = next
        } catch { return } // Only the places are lost, and the next change tries again.
    }

    // MARK: A window goes

    /// iPadOS took a scene away, or a window comes to the front. Its session tells whether the window was closed or only put away.
    func sceneLeft() {
        Task {
            // The session leaves the list a moment after its scene.
            try? await Task.sleep(for: .milliseconds(400))
            closeGoneWindows()
        }
    }
    func closeGoneWindows() {
        let sessions = Set(UIApplication.shared.openSessions.map(\.persistentIdentifier))
        // An empty list says nothing: some hosts do not keep one.
        guard !sessions.isEmpty else { return }
        for (name, window) in seated where !sessions.contains(name) && (window.scene == nil || window.scene?.activationState == .unattached) {
            seated[name] = nil
            close(window)
        }
    }
    /// The window is gone for good: what was typed in it is kept, its players end with their places noted, its tabs go to
    /// the leading browser, and the library closes if no other window shows it.
    func close(_ window: AppModel) {
        guard !window.windowClosed else { return }
        // Before it counts as closed: the last window of the library seals its unsaved text with the library.
        let last = window.inVault && !openWindows.contains { $0 !== window && $0.inVault }
        if last || window.unlockPrompt { lock(.closed(window.windowID)) }
        // Files from other apps that still wait for the answer where to save them.
        if !window.arrivals.isEmpty, let other = openWindows.first(where: { $0 !== window }) {
            other.arrivals += window.arrivals; window.arrivals = []
            other.saveArrivals(privately: false)
        }
        window.windowClosed = true
        if dragSource === window { activeExplorerDrag = nil; draggedEntries = []; dragSource = nil }
        presence.remove(window.windowID)
        if front === window { front = nil }
        let texts = window.unsavedFiles()
        for (entry, draft) in texts { rescue(draft, of: entry, from: window) }
        window.endWindow()
        if leadingWindow === window { leadingWindow = nil }
        updateScreenGuard()
        rememberWindows()
        if presence.left, inactiveSince == nil { background(openWindows.first ?? window) }
    }
    /// Keeps text that was typed and not saved as a file beside its original. Nothing happens without such text.
    func rescue(_ draft: PreviewWorkspace, of entry: ExplorerEntry, from window: AppModel) {
        guard let note = draft.note else { return }
        let session = window.privateAlbumSession, name = "Recovered " + entry.name, privately = entry.vaultID != nil, before = rescues
        let pending = entry.publicPath.flatMap { path in privately ? nil : UnsavedTexts.Text(path: path, text: note) }
        if let pending, !pendingPublicTexts.contains(pending) { pendingPublicTexts.append(pending) }
        // A lock that comes meanwhile waits for it.
        rescues = Task {
            await before?.value
            @MainActor func recipient() -> AppModel? {
                guard let other = self.window(privately: privately),
                      !privately || (session != nil && other.privateAlbumSession == session) else { return nil }
                return other
            }
            do {
                let data = Data(note.utf8), savedName: String
                if let id = entry.vaultID {
                    guard let session else { throw FMError.locked }
                    let parent = (try? await vault.item(id))?.parent
                    do { savedName = try await vault.importData(data, name: name, parent: parent, uniquing: true, session: session).name }
                    catch { savedName = try await vault.importData(data, name: name, parent: nil, uniquing: true, session: session).name }
                } else {
                    let folder = entry.publicPath.map { PublicStore.parent(of: $0) } ?? "Downloads"
                    let path: String
                    do { path = try await publicStore.save(data, named: name, in: folder) }
                    catch { path = try await publicStore.save(data, named: name, in: "Downloads") }
                    savedName = AppModel.name(of: path)
                }
                if let pending { pendingPublicTexts.removeAll { $0 == pending } }
                guard let other = recipient() else { return }
                other.notice = "Your unsaved text was kept as “" + savedName + "”."
                other.refreshSoon()
            } catch {
                // Even without a surviving editor, keep the exact draft in a durable retry.
                if pending != nil { keepUnsavedTexts() }
                if let id = entry.vaultID, let session {
                    let capsule = VaultWorkspace(folders: [], destination: .files, query: "",
                                                 drafts: [.init(item: id, name: entry.name, text: note)], textsOnly: true)
                    if let raw = try? JSONEncoder().encode(capsule), let sealed = try? await vault.sealWorkspace(raw, session: session) {
                        sealedWorkspaces.append(sealed); sealedTexts.append(sealed); keepUnsavedTexts()
                    }
                }
                // No private filename or draft is handed to another unlocked library/session.
                recipient()?.textQuestion = TextQuestion("Unsaved Text of “" + entry.name + "”", message: "It could not be saved: " + FileJob.message(error) + " Save it as a new file in the open folder.",
                                                         placeholder: "Name", initial: name, action: "Save") { [weak self] chosen in
                    guard let other = self?.window(privately: privately),
                          !privately || (session != nil && other.privateAlbumSession == session) else { return }
                    other.save(Data(note.utf8), named: chosen.isEmpty ? "Recovered.txt" : chosen)
                }
            }
        }
    }
    /// Windows that were opened for the private library close with it; if iPadOS keeps one it shows My Files.
    func closePrivateWindows(_ windows: [AppModel]) {
        for window in windows where window.openedForLibrary {
            window.openedForLibrary = false
            guard Self.severalWindows, openWindows.count(where: { $0.scene != nil }) > 1, let session = window.scene?.session else { continue }
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { _ in }
        }
    }
}
