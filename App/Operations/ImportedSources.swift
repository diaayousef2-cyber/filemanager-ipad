import Foundation
import FileManagerCore

/// The items a journaled import reads: outside the app, open for as long as the import may go on.
@MainActor final class ImportedSources {
    let root: URL
    let completed: JobReceiver?
    private let urls: [URL], paths: [String]
    private var open: [URL], cleanup: (@MainActor () -> Void)?

    /// `cleanup` removes temporary copies once they are no longer needed.
    init?(_ urls: [URL], restoring origin: CrossingOrigin? = nil, cleanup: (@MainActor () -> Void)? = nil, completed: JobReceiver? = nil) {
        guard let place = CrossingOrigin.common(urls) else { return nil }
        if let origin {
            // A missing selection may have been the only file in another folder. Use the original
            // relative paths and verify each resolved bookmark still points to the same tree.
            guard urls.count == origin.paths.count, let first = urls.first, let path = origin.paths.first else { return nil }
            var base = first.standardizedFileURL
            for _ in path.split(separator: "/") { base.deleteLastPathComponent() }
            guard Swift.zip(urls, origin.paths).allSatisfy({ url, path in
                (try? PathPolicy.existing(path)) != nil && base.appendingPathComponent(path).standardizedFileURL.path == url.standardizedFileURL.path
            }) else { return nil }
            root = base; paths = origin.paths
        } else { root = place.root; paths = place.paths }
        self.urls = urls; self.cleanup = cleanup; self.completed = completed
        open = urls.filter { $0.startAccessingSecurityScopedResource() }
    }
    /// A provider can fetch metadata over the network. Only bookmark sources actually in the plan.
    func prepare() async throws -> (paths: [String], missing: [String], origin: CrossingOrigin) {
        try await BackgroundWork.run { [urls, paths, root] in
            var found: [String] = [], missing: [String] = [], bookmarks: [Data] = []
            for (url, path) in Swift.zip(urls, paths) {
                try Task.checkCancellation()
                guard (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil else {
                    missing.append(url.lastPathComponent); continue
                }
                found.append(path)
                if let bookmark = try? url.bookmarkData() { bookmarks.append(bookmark) }
            }
            return (found, missing, CrossingOrigin(root: root.path, paths: found, bookmarks: bookmarks))
        }
    }
    func finish() {
        for url in open { url.stopAccessingSecurityScopedResource() }
        open = []
        cleanup?(); cleanup = nil
    }
    /// Finds the items of an unfinished import again; nil when they are gone, or this installation may not return to them.
    static func reopen(_ origin: CrossingOrigin) async -> ImportedSources? {
        let urls = await Task.detached(priority: .userInitiated) { () -> [URL] in
            var stale = false
            return origin.bookmarks.compactMap { try? URL(resolvingBookmarkData: $0, bookmarkDataIsStale: &stale) }
        }.value
        guard !Task.isCancelled, let sources = ImportedSources(urls, restoring: origin) else { return nil }
        let ready = try? await BackgroundWork.run {
            try urls.allSatisfy { url in
                try Task.checkCancellation()
                return (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
            }
        }
        guard ready == true else { sources.finish(); return nil }
        return sources
    }
}

/// How far an import into the public library is, in bytes, and the switch that pauses it.
@MainActor final class ImportMeasure {
    let monitor: CopyMonitor
    /// What was asked for and is there.
    private(set) var arrived: [String] = []
    private let facts: Facts, sources: [URL], job: FileJob

    private final class Facts: @unchecked Sendable {
        private let lock = NSLock()
        private var progress = CrossingProgress()
        func change(_ change: (inout CrossingProgress) -> Void) -> CrossingProgress { lock.withLock { change(&progress); return progress } }
    }
    init(_ job: FileJob, _ sources: [URL]) {
        let facts = Facts()
        self.job = job; self.sources = sources; self.facts = facts
        monitor = CopyMonitor { [sink = job.sink] bytes in sink.report(facts.change { $0.bytesDone = bytes }) }
    }
    func start() async throws {
        let bytes = try await BackgroundWork.run { [sources] in sources.reduce(Int64(0)) { $0 + CopyMonitor.size(of: $1) } }
        job.report(facts.change { $0.bytesTotal = bytes; $0.itemsTotal = sources.count })
    }
    func current(_ name: String) { job.report(facts.change { $0.current = name }) }
    func note(_ path: String) { arrived.append(path); job.report(facts.change { $0.itemsDone = arrived.count }) }
}
