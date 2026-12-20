import Foundation

/// Watches the public folder on screen, so files added, removed or renamed from a computer
/// (Finder or iTunes file sharing) or the Files app appear while the app runs. Events are
/// coalesced: at most one refresh a second, whatever is copied in.
@MainActor final class PublicFolderWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var watched: URL?
    private var pending: Task<Void, Never>?
    private var lastFired = Date.distantPast
    private let changed: @MainActor () -> Void
    init(changed: @escaping @MainActor () -> Void) { self.changed = changed }

    /// Watches `folder`, or nothing for nil.
    func watch(_ folder: URL?) {
        guard folder?.standardizedFileURL != watched?.standardizedFileURL || (folder != nil && source == nil) else { return }
        stop()
        guard let folder else { return }
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .link, .extend], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let current = self.source else { return }
                // The folder itself went away or was renamed: watch again after the refresh.
                if !current.data.intersection([.delete, .rename]).isEmpty { self.watched = nil }
                self.schedule()
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source; watched = folder
    }
    func stop() {
        pending?.cancel(); pending = nil
        source?.cancel(); source = nil; watched = nil
    }
    private func schedule() {
        guard pending == nil else { return }
        let wait = max(0.3, 1 - Date().timeIntervalSince(lastFired))
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.pending = nil; self.lastFired = Date()
            self.changed()
        }
    }
}
