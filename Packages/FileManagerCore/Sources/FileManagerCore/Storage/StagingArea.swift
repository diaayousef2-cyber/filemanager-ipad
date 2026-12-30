import Foundation

/// Unpublished files live outside the Files-visible library and its backups.
public enum StagingArea {
    private static var temporary: URL { FileManager.default.temporaryDirectory }
    private static let name = "FileManagerTransactions"
    private static var root: URL { temporary.appendingPathComponent(name, isDirectory: true) }
    public static func freshURL() throws -> URL { try freshURLs(1)[0] }
    /// Unused names for `count` files, checking the area once.
    static func freshURLs(_ count: Int) throws -> [URL] {
        let root = root
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: attributes)
        try FileSystemSupport.requireDirectory(root)
        return (0..<count).map { _ in root.appendingPathComponent(UUID().uuidString) }
    }
    /// Call once at process initialization, before accepting any operations. What an interruption
    /// left behind can be a whole library or a folder of films: it steps aside with one rename and
    /// is deleted in the background, so launching never waits for it.
    public static func cleanInterruptedTransactions() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: root.path) {
            try fm.moveItem(at: root, to: temporary.appendingPathComponent(name + "-" + UUID().uuidString, isDirectory: true))
        }
        let prefix = name + "-"
        let retired = ((try? fm.contentsOfDirectory(atPath: temporary.path)) ?? []).filter {
            $0.hasPrefix(prefix) && UUID(uuidString: String($0.dropFirst(prefix.count))) != nil
        }
        guard !retired.isEmpty else { return }
        let folder = temporary
        Task.detached(priority: .utility) {
            for name in retired {
                let url = folder.appendingPathComponent(name, isDirectory: true)
                // Only our generated transaction directories, never a similarly named ordinary temp file.
                if (try? FileSystemSupport.requireDirectory(url)) != nil { try? FileManager.default.removeItem(at: url) }
            }
        }
    }
}
