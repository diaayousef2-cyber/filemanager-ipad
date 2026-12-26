import Foundation
import FileManagerCore

/// Running file operations, and saving generated files beside their source.
extension AppModel {
    // MARK: Operations

    /// Starts a file operation as a job. Jobs run side by side (heavy ones queue per library),
    /// report progress and failed items to the operation center, and end with one coalesced
    /// refresh of the listing. A job of the private library is cancelled when it locks; UI
    /// effects of any job only apply while its library is still the one shown.
    @discardableResult
    func startJob(_ title: String, symbol: String = "gearshape.2", weight: FileJob.Weight = .heavy, onError: (@MainActor (Error) -> Void)? = nil,
                  cleanup: (@MainActor () -> Void)? = nil, _ action: @escaping @MainActor (FileJob) async throws -> Void) -> FileJob {
        let privateMode = inVault, token = epoch
        let job = FileJob(title: title, symbol: symbol, privateLibrary: privateMode, weight: weight, origin: fileInteractionSession)
        operations.start(job, body: { job in
            guard token == self.epoch || !privateMode else { throw CancellationError() }
            try await action(job)
        }, ended: { [self] job, error in
            // Temporary copies go whatever happened, also when the job never got its turn. The job keeps this model until
            // then, also when its window was closed: the others hear of the changes from it.
            cleanup?()
            // A private job that ends after its library locked leaves no trace (its title names files).
            if privateMode, !self.inVault || token != self.epoch { self.operations.remove(job); return }
            let current = token == self.epoch && privateMode == self.inVault
            if let error, !(error is CancellationError), current {
                if let onError, !self.windowClosed { onError(error) } else { (self.windowClosed ? self.center.window(privately: privateMode) : self)?.notice = FileJob.message(error) }
            }
            if error is CancellationError, current, job.weight == .heavy { self.showToast("Cancelled", symbol: "xmark.circle") }
            if current, !self.windowClosed { self.refreshSoon() }
            // The other windows show it too: public folders are watched, but not private ones, albums or what lies deeper.
            self.center.filesChanged(privately: privateMode, by: self)
        })
        return job
    }
    /// Quick work that is not a file operation (opening a file, starting a playlist): it is not
    /// listed with the jobs, and an error becomes a notice.
    func attempt(_ action: @escaping @MainActor () async throws -> Void) {
        let origin = fileInteractionSession
        Task {
            guard !windowClosed, origin == fileInteractionSession else { return }
            do { try await action() }
            catch is CancellationError {}
            catch { if !windowClosed, origin == fileInteractionSession { notice = FileJob.message(error) } }
        }
    }
    /// A job without its own reporting (editor exports, saves).
    @discardableResult
    func run(_ title: String, symbol: String = "gearshape.2", weight: FileJob.Weight = .heavy, onError: (@MainActor (Error) -> Void)? = nil,
             _ action: @escaping @MainActor () async throws -> Void) -> FileJob {
        startJob(title, symbol: symbol, weight: weight, onError: onError) { _ in try await action() }
    }
    /// One refresh for many jobs that end close together.
    func refreshSoon() {
        guard !windowClosed else { return }
        refreshAfterJobs?.cancel()
        refreshAfterJobs = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, !self.windowClosed else { return }
            await self.refresh()
        }
    }

    // MARK: Saving what the app made

    /// Capture the token in the initiating UI action, not when a long render eventually
    /// finishes. Reopening the same backup may give identical item IDs a *new* session.
    private func mediaParent(for source: ExplorerEntry, session token: UUID?) async throws -> (id: UUID?, token: UUID) {
        guard let id = source.vaultID, let token, inVault, privateAlbumSession == token else { throw FMError.locked }
        // The source can have been deleted meanwhile. What was made of it, perhaps for an hour, is still wanted.
        let visible = await vault.isVisible(id), item = visible ? try? await vault.item(id) : nil
        guard privateAlbumSession == token else { throw FMError.locked }
        if item == nil { sayElsewhere(source, "at the top of the library") }
        return (item?.parent, token)
    }
    /// Beside the source; Downloads when its folder was renamed, moved or deleted meanwhile.
    private func publicParent(for source: ExplorerEntry) -> String {
        guard let path = source.publicPath else { return "Downloads" }
        let folder = PublicStore.parent(of: path)
        if folder.isEmpty { return folder }
        if let url = try? publicStore.fileURL(folder), Self.isDirectory(url) { return folder }
        sayElsewhere(source, "in Downloads")
        return "Downloads"
    }
    private func sayElsewhere(_ source: ExplorerEntry, _ place: String) {
        notice = "“" + source.name + "” is no longer where it was, so the new file was saved " + place + "."
    }
    func saveGeneratedData(_ data: Data, name: String, source: ExplorerEntry, session: UUID?) async throws {
        try Task.checkCancellation()
        if source.vaultID != nil {
            let target = try await mediaParent(for: source, session: session)
            try await vault.importData(data, name: name, parent: target.id, uniquing: true, session: target.token)
        } else {
            try await publicStore.save(data, named: name, in: publicParent(for: source))
        }
    }
    /// Where frames of a video go: a "<video> Frames" folder beside it, made the first time.
    enum FrameFolder { case publicPath(String), vault(id: UUID, session: UUID) }
    func frameFolder(for source: ExplorerEntry, session: UUID?) async throws -> FrameFolder {
        let name = MediaOutputName.stem(source.name, fallback: "Video") + " Frames"
        if source.vaultID != nil {
            let target = try await mediaParent(for: source, session: session)
            if let existing = try await vault.list(parent: target.id).first(where: { $0.folder && $0.name == name }) {
                return .vault(id: existing.id, session: target.token)
            }
            return .vault(id: try await vault.createFolder(name: name, parent: target.id, session: target.token).id, session: target.token)
        }
        let parent = publicParent(for: source)
        let path = parent.isEmpty ? name : parent + "/" + name
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: try publicStore.fileURL(path).path, isDirectory: &directory), directory.boolValue { return .publicPath(path) }
        return .publicPath(try await publicStore.createFolder(name, in: parent))
    }
    func saveFrameImage(_ data: Data, name: String, in folder: FrameFolder) async throws {
        try Task.checkCancellation()
        switch folder {
        case let .vault(id, token): try await vault.importData(data, name: name, parent: id, uniquing: true, session: token)
        case let .publicPath(path): try await publicStore.save(data, named: name, in: path)
        }
    }
    func saveGeneratedFile(_ url: URL, name: String, source: ExplorerEntry, session: UUID?) async throws {
        try Task.checkCancellation()
        if source.vaultID != nil {
            let target = try await mediaParent(for: source, session: session)
            try await vault.importFile(url, name: name, parent: target.id, session: target.token)
        } else {
            try await publicStore.adopt(url, named: name, in: publicParent(for: source))
        }
    }
}
