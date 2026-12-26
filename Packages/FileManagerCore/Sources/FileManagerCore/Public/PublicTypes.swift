import Foundation

/// The name and identity that the producer actually published. Reading only
/// the pathname later could bind Undo to a different file put there by Files.
public struct PublicPublication: Equatable, Sendable {
    public let path: String
    public let identity: PublicFileIdentity
    public let displacedTrash: UUID?
    init(path: String, identity: PublicFileIdentity, displacedTrash: UUID? = nil) {
        self.path = path; self.identity = identity; self.displacedTrash = displacedTrash
    }
}

public struct PublicEntry: Identifiable, Sendable {
    public var id: String { path }
    public var path: String
    public var name: String
    public var folder: Bool
    public var size: Int64
    public var modified: Date
    public var anchor: Bool
    public var created: Date?
    public var identity: PublicFileIdentity?
    /// Visible children, for folders.
    public var childCount: Int?
    /// The video's chosen thumbnail; nil is automatic.
    public var thumbnail: ThumbnailChoice?
    public var annotation: ItemAnnotation?
    /// When the item arrived in its folder (APFS "date added"): import, save or move.
    public var added: Date?
    public init(path: String, name: String, folder: Bool, size: Int64, modified: Date, anchor: Bool, created: Date? = nil,
                childCount: Int? = nil, thumbnail: ThumbnailChoice? = nil, identity: PublicFileIdentity? = nil, annotation: ItemAnnotation? = nil) {
        self.path = path; self.name = name; self.folder = folder; self.size = size; self.modified = modified; self.anchor = anchor
        self.created = created; self.childCount = childCount; self.thumbnail = thumbnail; self.identity = identity; self.annotation = annotation
    }
    public var kind: FileKind { folder ? .folder : FileKind(extension: (name as NSString).pathExtension) }
}

/// A file revision for destructive actions based on an earlier scan.
public struct PublicFileRevision: Equatable, Sendable {
    public let identity: PublicFileIdentity
    public let size: Int64
    public let modified: Date
    public let observation: DuplicateFileStamp?
    public init(identity: PublicFileIdentity, size: Int64, modified: Date, observation: DuplicateFileStamp? = nil) {
        self.identity = identity; self.size = size; self.modified = modified; self.observation = observation
    }
    public func matches(_ url: URL) -> Bool {
        if let observation { return observation.describes(identity, size: size, modified: modified) && observation.matches(url) }
        #if os(Linux)
        guard let current = PublicFileIdentity.linuxMetadata(url), !current.folder else { return false }
        return current.identity == identity && current.size == size && current.modified == modified
        #else
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              PublicFileIdentity(attributes: attributes) == identity,
              (attributes[.size] as? NSNumber)?.int64Value == size,
              attributes[.modificationDate] as? Date == modified else { return false }
        return true
        #endif
    }
}

/// An item waiting in the public Recently Deleted folder.
public struct TrashedEntry: Identifiable, Sendable {
    public let id: UUID
    public let name: String
    /// Where the item lived, relative to the library root.
    public let originalPath: String
    public let date: Date
    public let folder: Bool
    public let size: Int64
    /// The folder's own color, so it is drawn here as it was.
    public var folderTone: String? = nil
    public var kind: FileKind { folder ? .folder : FileKind(extension: (name as NSString).pathExtension) }
}

/// A folder for the destination picker.
public struct PublicFolder: Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public let name: String
    public var folderTone: String? = nil
}
