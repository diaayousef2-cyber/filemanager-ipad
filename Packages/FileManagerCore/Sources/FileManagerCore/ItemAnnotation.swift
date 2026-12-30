import Foundation

/// Sparse, independently editable metadata. No copies of the original media.
/// Public items carry the record in one xattr; private records live in an
/// authenticated sidecar keyed by immutable item UUID.
public struct ItemAnnotation: Codable, Hashable, Sendable {
    public static let maximumNoteBytes = 4096
    public static let maximumEncodedBytes = 16 * 1024
    public var note: String?
    public var alwaysLoop: ABLoop?
    public var folderArtwork: AlbumCover?
    /// The name of a `FolderTone`; nil follows the library. Kept as it is when this version does not know it.
    public var folderTone: String?
    /// The `FileKind` a file always opens as, whatever its name says; nil goes by the name.
    public var openAs: String?
    public init(note: String? = nil, alwaysLoop: ABLoop? = nil, folderArtwork: AlbumCover? = nil, folderTone: String? = nil, openAs: String? = nil) {
        self.note = note; self.alwaysLoop = alwaysLoop; self.folderArtwork = folderArtwork; self.folderTone = folderTone; self.openAs = openAs
    }
    static func opens(_ kind: String) -> Bool { FileKind(rawValue: kind).map { $0 != .folder } ?? false }
    /// A color that cannot be read is no reason to lose the description beside it.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        note = try values.decodeIfPresent(String.self, forKey: .note)
        alwaysLoop = try values.decodeIfPresent(ABLoop.self, forKey: .alwaysLoop)
        folderArtwork = try values.decodeIfPresent(AlbumCover.self, forKey: .folderArtwork)
        folderTone = (try? values.decodeIfPresent(String.self, forKey: .folderTone)).flatMap { $0 }.flatMap { FolderTone.storable($0) ? $0 : nil }
        openAs = (try? values.decodeIfPresent(String.self, forKey: .openAs)).flatMap { $0 }.flatMap { Self.opens($0) ? $0 : nil }
    }
    public var isEmpty: Bool { note == nil && alwaysLoop == nil && folderArtwork == nil && folderTone == nil && openAs == nil }
    public func validate(privateMode: Bool, kind: FileKind? = nil) throws {
        if let note { guard !note.isEmpty, note.utf8.count <= Self.maximumNoteBytes else { throw FMError.invalidData } }
        if let loop = alwaysLoop {
            guard kind == nil || kind == .video || kind == .audio,
                  loop.start.isFinite, loop.start >= 0, let end = loop.end, end.isFinite,
                  end - loop.start >= ABLoop.minimumLength - 0.000001 else { throw FMError.invalidData }
        }
        if let tone = folderTone { guard kind == nil || kind == .folder, FolderTone.storable(tone) else { throw FMError.invalidData } }
        if let openAs { guard kind != .folder, Self.opens(openAs) else { throw FMError.invalidData } }
        if let artwork = folderArtwork {
            guard kind == nil || kind == .folder, artwork.valid else { throw FMError.invalidData }
            if privateMode {
                guard artwork.source.item != nil, artwork.source.path == nil, artwork.source.identity == nil else { throw FMError.invalidData }
            } else {
                guard artwork.source.item == nil, let path = artwork.source.path else { throw FMError.invalidData }
                try PathPolicy.existing(path)
            }
        }
    }
    public func encoded(privateMode: Bool, kind: FileKind? = nil) throws -> Data {
        try validate(privateMode: privateMode, kind: kind)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumEncodedBytes else { throw FMError.tooLarge }
        return data
    }
    public static func decode(_ data: Data, privateMode: Bool) throws -> Self {
        guard data.count <= maximumEncodedBytes else { throw FMError.tooLarge }
        let value = try JSONDecoder().decode(Self.self, from: data)
        try value.validate(privateMode: privateMode)
        return value
    }
    /// The parts of a private record's metadata that can be read. Something another version wrote
    /// differently must not take the description beside it along, nor the record that holds it.
    static func surviving(_ data: Data) -> Self? {
        if let whole = try? decode(data, privateMode: true) { return whole.isEmpty ? nil : whole }
        struct Part<Value: Decodable>: Decodable {
            let value: Value?
            init(from decoder: Decoder) throws { value = try? decoder.singleValueContainer().decode(Value.self) }
        }
        struct Parts: Decodable { var note: Part<String>?, alwaysLoop: Part<ABLoop>?, folderArtwork: Part<AlbumCover>?, folderTone: Part<String>?, openAs: Part<String>? }
        guard data.count <= maximumEncodedBytes, let parts = try? JSONDecoder().decode(Parts.self, from: data) else { return nil }
        let kept = [Self(note: parts.note?.value), Self(alwaysLoop: parts.alwaysLoop?.value), Self(folderArtwork: parts.folderArtwork?.value), Self(folderTone: parts.folderTone?.value), Self(openAs: parts.openAs?.value)]
            .filter { (try? $0.validate(privateMode: true)) != nil }
        let result = Self(note: kept.lazy.compactMap(\.note).first, alwaysLoop: kept.lazy.compactMap(\.alwaysLoop).first,
                          folderArtwork: kept.lazy.compactMap(\.folderArtwork).first, folderTone: kept.lazy.compactMap(\.folderTone).first,
                          openAs: kept.lazy.compactMap(\.openAs).first)
        return result.isEmpty ? nil : result
    }
}

/// Field-level edits are merged inside the store actor so independent
/// thumbnail, description and loop changes cannot overwrite each other.
public enum ItemAnnotationPatch: Sendable {
    case note(String?)
    case folderArtwork(AlbumCover?)
    case alwaysLoop(ABLoop?)
    case folderTone(String?)
    case openAs(FileKind?)
    public func applying(to previous: ItemAnnotation?) -> ItemAnnotation? {
        var next = previous ?? ItemAnnotation()
        switch self {
        case .note(let value): next.note = value
        case .folderArtwork(let value): next.folderArtwork = value
        case .alwaysLoop(let value): next.alwaysLoop = value
        case .folderTone(let value): next.folderTone = value
        case .openAs(let value): next.openAs = value?.rawValue
        }
        return next.isEmpty ? nil : next
    }
}
