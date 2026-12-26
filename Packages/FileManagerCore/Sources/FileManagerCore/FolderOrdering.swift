/// A folder reorder changes one key, not every folder's disk revision. Saving a
/// batch is all-or-nothing: no arbitrary eviction or silently truncated tail.
public enum FolderOrdering {
    public typealias Map = [String: [String]]
    public static let folderLimit = 20_000, itemLimit = 200_000, byteLimit = 16 * 1_048_576
    public static func replacing(_ edits: Map, in original: Map) throws -> Map {
        var next = original
        for (folder, keys) in edits {
            guard keys.count <= itemLimit else { throw FMError.tooLarge }
            next[folder] = keys.isEmpty ? nil : keys
        }
        guard next.count <= folderLimit else { throw FMError.tooLarge }
        return next
    }
}
