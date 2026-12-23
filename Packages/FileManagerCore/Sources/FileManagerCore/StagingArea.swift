import Foundation

/// Unpublished files live outside the Files-visible library and its backups.
public enum StagingArea {
    private static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("FileManagerTransactions", isDirectory: true) }
    public static func freshURL() throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        let flags = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw FMError.invalidPath }
        return root.appendingPathComponent(UUID().uuidString)
    }
    /// Call once at process initialization, before accepting any operations.
    public static func cleanInterruptedTransactions() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }
}
