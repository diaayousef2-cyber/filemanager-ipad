import Foundation

/// Text that was typed and not saved, kept on the disk only while the app is away: iPadOS may end it there at any moment
/// and without a word. At the next start each text becomes a file of its own beside its original.
public struct UnsavedTexts: Codable, Equatable, Sendable {
    public struct Text: Codable, Equatable, Sendable {
        /// The public file it was typed in.
        public var path: String
        public var text: String
        public init(path: String, text: String) { self.path = path; self.text = text }
        /// Text editors preserve exact bytes, including intentionally different Unicode normalizations.
        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.path == rhs.path && lhs.text.utf8.elementsEqual(rhs.text.utf8) }
    }
    public var texts: [Text]
    /// Those of a private library, sealed by it: only the library that sealed them opens them.
    public var sealed: [Data]
    public init(texts: [Text] = [], sealed: [Data] = []) { self.texts = texts; self.sealed = sealed }
    public var isEmpty: Bool { texts.isEmpty && sealed.isEmpty }

    static let limit = 128 * 1_048_576
    /// Strict startup read. A missing record is normal; an unreadable, damaged or oversized one
    /// must never be mistaken for permission to replace the owner's only recovery copy.
    public static func load(_ url: URL) throws -> Self? {
        guard var value = try decode(url) else { return nil }
        // Never dereference an invalid path from a damaged record. Rescue its text into
        // Downloads instead of silently dropping those bytes when the checkpoint is consumed.
        for i in value.texts.indices where (try? PathPolicy.existing(value.texts[i].path)) == nil {
            value.texts[i].path = "Downloads/Untitled.txt"
        }
        return value.isEmpty ? nil : value
    }
    private static func decode(_ url: URL) throws -> Self? {
        guard try FileSystemSupport.Stamp.existing(url) != nil else { return nil }
        do { return try JSONDecoder().decode(Self.self, from: BoundedIO.read(url, limit: limit)) }
        catch let error where FileSystemSupport.isMissing(error) { return nil }
    }
    /// Best-effort inspection returns only entries already pointing at known-safe paths.
    public static func read(_ url: URL) -> Self? {
        guard var value = try? decode(url) else { return nil }
        value.texts.removeAll { (try? PathPolicy.existing($0.path)) == nil }
        return value.isEmpty ? nil : value
    }
    /// Without any text the file goes.
    public func write(_ url: URL) throws { try write(url, limit: Self.limit) }
    func write(_ url: URL, limit: Int) throws {
        guard !isEmpty else {
            // A directory in this slot is damaged state, not a tree that cleanup owns.
            guard try FileSystemSupport.Stamp.existing(url) != nil else { return }
            do { try FileManager.default.removeItem(at: url) }
            catch let error where FileSystemSupport.isMissing(error) { return }
            return
        }
        let data = try JSONEncoder().encode(self)
        guard data.count <= limit else { throw FMError.tooLarge }
        try FileSystemSupport.publish(data, to: url, replacing: FileManager.default.fileExists(atPath: url.path))
    }
}
