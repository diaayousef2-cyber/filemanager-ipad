import FileManagerCore

/// The listing snapshot at the time of the tap, in its displayed order. Scans never occupy the
/// UI actor or touch storage. An all-media album (or a folder of one kind) reuses the existing
/// array instead of allocating another list of potentially hundreds of thousands of entries.
enum ExplorerMediaQueue {
    nonisolated static func make(_ entries: [ExplorerEntry], kind: FileKind, mixed: Bool = false) async throws -> [ExplorerEntry] {
        try Task.checkCancellation()
        guard kind.media, !entries.isEmpty else { return [] }
        return try await BackgroundWork.run {
            var selected: [ExplorerEntry]?
            for (index, entry) in entries.enumerated() {
                if index & 255 == 0 { try Task.checkCancellation() }
                if mixed ? entry.kind.media : entry.kind == kind {
                    selected?.append(entry)
                } else if selected == nil {
                    selected = Array(entries[..<index])
                }
            }
            return selected ?? entries
        }
    }
}
