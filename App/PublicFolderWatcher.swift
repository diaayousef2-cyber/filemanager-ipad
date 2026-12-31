import Foundation

/// One refresh per second at most, with a short settling window before a
/// burst's first refresh. Wall-clock corrections must never delay Files updates.
struct PublicFolderEventWindow {
    typealias Instant = ContinuousClock.Instant
    private(set) var registration: UInt64 = 0
    private var waiting = false
    private var lastDelivery: Instant?

    mutating func invalidate() {
        registration &+= 1
        waiting = false
    }
    mutating func schedule(_ token: UInt64, now: Instant) -> Instant? {
        guard token == registration, !waiting else { return nil }
        waiting = true
        let settled = now.advanced(by: .milliseconds(300))
        return lastDelivery.map { max(settled, $0.advanced(by: .seconds(1))) } ?? settled
    }
    mutating func delivered(_ token: UInt64, now: Instant) -> Bool {
        guard token == registration, waiting else { return false }
        waiting = false; lastDelivery = now
        return true
    }
}

/// Watches the public folder on screen so Finder, iTunes, and Files changes
/// appear while the app runs. No polling or persistent state.
@MainActor final class PublicFolderWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var watched: URL?
    private var pending: Task<Void, Never>?
    private var events = PublicFolderEventWindow()
    private let clock = ContinuousClock()
    private let changed: @MainActor () -> Void
    init(changed: @escaping @MainActor () -> Void) { self.changed = changed }

    /// Watches `folder`, or nothing for nil.
    func watch(_ folder: URL?) {
        guard let folder else {
            // A rename/delete invalidates watched even while its descriptor still exists.
            if source != nil { stop() }
            return
        }
        let path = folder.standardizedFileURL
        guard source == nil || path != watched else { return }
        stop()
        let descriptor = open(path.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .delete, .rename, .link, .extend], queue: .main)
        let token = events.registration
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, token == self.events.registration, let current = self.source else { return }
                if !current.data.intersection([.delete, .rename]).isEmpty { self.watched = nil }
                self.schedule(token)
            }
        }
        source.setCancelHandler { close(descriptor) }
        self.source = source; watched = path
        source.resume()
    }
    func stop() {
        events.invalidate()
        pending?.cancel(); pending = nil
        source?.cancel(); source = nil; watched = nil
    }
    private func schedule(_ token: UInt64) {
        guard let deadline = events.schedule(token, now: clock.now) else { return }
        pending = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self, self.events.delivered(token, now: self.clock.now) else { return }
            self.pending = nil
            self.changed()
        }
    }
}
