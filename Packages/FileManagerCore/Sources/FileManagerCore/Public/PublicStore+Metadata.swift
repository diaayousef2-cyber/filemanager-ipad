import Foundation

/// Descriptions, loops, folder covers and thumbnail choices, kept in extended attributes of the item
/// itself, so moves and renames carry them along.
extension PublicStore {
    /// The thumbnail choice kept with a video file (for entries made outside a listing).
    public nonisolated static func thumbnail(at url: URL) -> ThumbnailChoice? {
        ItemAttributes.thumbnail(at: url.path, video: FileKind(extension: url.pathExtension) == .video, image: FileKind(extension: url.pathExtension) == .image)
    }
    /// Stores the video's thumbnail choice with the file (nil: automatic).
    public nonisolated func setThumbnail(_ path: String, choice: ThumbnailChoice?, expectedIdentity: PublicFileIdentity? = nil) throws {
        let url = try PathPolicy.child(path, of: root)
        if let choice { guard choice.valid else { throw FMError.invalidData } }
        guard let identity = PublicFileIdentity.read(url), expectedIdentity == nil || expectedIdentity == identity else { throw FMError.conflict }
        let existing = try readMutationAttribute(ItemAttributes.thumbnail, url.path)
        let legacy = try readMutationAttribute(ItemAttributes.poster, url.path)
        let next = choice?.encoded()
        let samePresentation: Bool
        if let choice, let existing, let old = ThumbnailChoice(encoded: existing) { samePresentation = old.samePresentation(as: choice) }
        else { samePresentation = false }
        let changeChoice = !samePresentation && existing != next
        guard changeChoice || legacy != nil else { return }
        guard PublicFileIdentity.read(url) == identity else { throw FMError.conflict }
        if changeChoice { try ItemAttributes.set(ItemAttributes.thumbnail, next, at: url.path) }
        if legacy != nil { try ItemAttributes.set(ItemAttributes.poster, nil, at: url.path) }
        try FileSystemSupport.synchronizeItemMetadata(url)
    }

    public nonisolated static func annotation(at url: URL) -> ItemAnnotation? {
        ItemAttributes.annotation(at: url.path)
    }
    /// One nonrepetitive metadata write, attached to the item so moves and renames
    /// are handled by the filesystem. Never replace unreadable existing metadata.
    public func updateAnnotation(_ path: String, patch: ItemAnnotationPatch, expectedIdentity: PublicFileIdentity? = nil) throws {
        _ = try mutateAnnotation(path, expectedIdentity: expectedIdentity) { patch.applying(to: $0) }
    }
    /// Colors a folder; nil follows the library. Returns what it had before, for Undo.
    public func setFolderTone(_ path: String, tone: String?, expectedIdentity: PublicFileIdentity? = nil) throws -> String? {
        var before: String?
        _ = try mutateAnnotation(path, expectedIdentity: expectedIdentity) { old in
            before = old?.folderTone
            return ItemAnnotationPatch.folderTone(tone).applying(to: old)
        }
        return before
    }
    public func setAnnotation(_ path: String, value: ItemAnnotation?, expectedIdentity: PublicFileIdentity? = nil) throws {
        _ = try mutateAnnotation(path, expectedIdentity: expectedIdentity) { _ in value }
    }
    /// One authoritative, throwing read per edit. A patch never merges into a
    /// fabricated empty annotation; unrelated notes, loops and artwork survive.
    @discardableResult
    private func mutateAnnotation(_ path: String, expectedIdentity: PublicFileIdentity?,
                                  _ transform: (ItemAnnotation?) -> ItemAnnotation?) throws -> Bool {
        let url = try PathPolicy.child(path, of: root)
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        guard values.isDirectory == true || values.isRegularFile == true,
              let identity = PublicFileIdentity.read(url), expectedIdentity == nil || expectedIdentity == identity else { throw FMError.conflict }
        let kind: FileKind = values.isDirectory == true ? .folder : FileKind(extension: url.pathExtension)
        let prior = try readMutationAttribute(ItemAttributes.annotation, url.path).map { try ItemAnnotation.decode($0, privateMode: false) }
        let next = transform(prior).flatMap { $0.isEmpty ? nil : $0 }
        guard prior != next else { return false }
        let data = try next?.encoded(privateMode: false, kind: kind)
        guard PublicFileIdentity.read(url) == identity else { throw FMError.conflict }
        try ItemAttributes.set(ItemAttributes.annotation, data, at: url.path)
        try FileSystemSupport.synchronizeItemMetadata(url)
        return true
    }

    /// Compare and merge the old cover in the same actor step; do not replace
    /// unrelated metadata or a newer, deliberately chosen picture.
    @discardableResult
    public func repairFolderArtwork(_ path: String, expectedIdentity: PublicFileIdentity,
                                    prior: AlbumCover, replacement: AlbumCover) throws -> Bool {
        let url = try PathPolicy.child(path, of: root)
        guard prior != replacement, PublicFileIdentity.read(url) == expectedIdentity, Self.isDirectory(url) else { return false }
        return try mutateAnnotation(path, expectedIdentity: expectedIdentity) { old in
            guard var note = old, note.folderArtwork == prior else { return old }
            note.folderArtwork = replacement
            return note
        }
    }
}
