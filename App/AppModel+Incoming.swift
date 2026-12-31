import Foundation
import FileManagerCore

extension AppModel {
    /// Nothing goes into the private library unasked.
    private func receive(_ url: URL) {
        guard inVault else { importURLs([url], cleanup: [url], completed: arrival(in: creationAlbum)); return }
        arrivals.append(url)
        let what = arrivals.count == 1 ? "“" + url.lastPathComponent + "”" : Format.count(arrivals.count, "file")
        var ask = Confirmation("Where should " + what + " be saved?", message: "Another app opened " + (arrivals.count == 1 ? "it" : "them") + " with File Manager.",
                               action: "Save in Private Library", destructive: false) { [weak self] in self?.saveArrivals(privately: true) }
        ask.other = ("Save in My Files", { [weak self] in self?.saveArrivals(privately: false) })
        ask.cancelled = { [weak self] in
            guard let self else { return }
            DisposableImports(arrivals, cleanup: arrivals, excluded: [publicStore.root, vault.root, support]).discard(); arrivals = []
        }
        question = ask
    }
    /// Also when the library locks before there was an answer: then they go where everything goes without it.
    func saveArrivals(privately: Bool) {
        let files = arrivals
        guard !files.isEmpty else { return }
        arrivals = []
        if privately { importURLs(files, into: .vaultFolder(listsVault && browsingFolder ? vaultFolder : nil), cleanup: files, completed: listsVault ? arrival(in: creationAlbum) : nil) }
        else { importURLs(files, into: inVault ? .publicFolder("Downloads") : creationTarget, cleanup: files) }
    }

    /// A file another app opened with File Manager. Files opened in place from the app's own
    /// Documents (the Files app's "On My iPad › File Manager") are shown where they are, not copied.
    func openIncoming(_ url: URL) {
        guard !windowClosed else { return }
        let root = publicStore.root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let privateRoot = vault.root.standardizedFileURL.resolvingSymlinksInPath().path
        guard path != privateRoot, !path.hasPrefix(privateRoot + "/") else { return }
        // A copy iPadOS left in the inbox is removed once it is in the library; an original elsewhere never is.
        guard path.hasPrefix(root) else { receive(url); return }
        let relative = String(path.dropFirst(root.count))
        guard !inVault, !unlockPrompt, (try? PathPolicy.existing(relative)) != nil else { return }
        // Revealing a parent and opening its child is one navigation intent. Starting a
        // second navigation request here used to cancel the pending reveal before it ran.
        guard let canonicalURL = try? publicStore.fileURL(relative),
              let attributes = try? FileManager.default.attributesOfItem(atPath: canonicalURL.path),
              let type = attributes[.type] as? FileAttributeType, type == .typeDirectory || type == .typeRegular else {
            notice = "This item is no longer available."; return
        }
        let isFolder = type == .typeDirectory
        let target = isFolder ? relative : PublicStore.parent(of: relative)
        let identity = PublicFileIdentity(attributes: attributes)
        let fallback = ExplorerEntry(id: relative, name: canonicalURL.lastPathComponent, kind: FileKind(extension: canonicalURL.pathExtension),
                                     size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                                     modified: attributes[.modificationDate] as? Date ?? .distantPast, publicPath: relative, publicIdentity: identity)
        remember(); openedFrom = nil
        // Not behind a film.
        if !fallback.kind.media { stepPlayerAside() }
        let origin = fileInteractionSession, request = UUID(); navigationRequest = request
        settingsShown = false; selecting = false; clearSearch()
        destination = .files; breadcrumbs = publicBreadcrumbs(target); highlighted = isFolder ? nil : relative
        Task {
            @MainActor func current() -> Bool {
                !windowClosed && request == navigationRequest && origin == fileInteractionSession && !inVault && !unlockPrompt
                    && destination == .files && publicFolder == target
            }
            guard current() else { return }
            await refresh()
            guard !isFolder, current() else { return }
            // Prefer the arranged siblings and the file's real name, artwork and annotation.
            await visibilityTask?.value
            guard current() else { return }
            let entry = listing.context == listingContext ? listing.entry(relative) : nil
            guard identity == nil || entry == nil || entry?.publicIdentity == identity else {
                notice = "The file has moved or been replaced."; return
            }
            guard entry != nil || identity != nil else { notice = "This file is no longer available."; return }
            let source = entry ?? fallback
            do {
                let queue = try await ExplorerMediaQueue.make(visible, kind: source.kind)
                guard current() else { return }
                let file = try await open(source, as: source.openAs)
                guard current() else { return }
                present(file, queue: queue)
            } catch is CancellationError {} catch { if current() { notice = FileJob.message(error) } }
        }
    }
}
