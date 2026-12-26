import SwiftUI
import FileManagerCore

/// Long-press a visual file, choose any real folder in its own library, then
/// use the same editor as Folder Picture. Only the folder's metadata changes.
struct FolderCoverDestination: View {
    let source: ExplorerEntry
    @State private var folder: ExplorerEntry?
    var body: some View {
        Group {
            if let folder {
                FolderThumbnailEditor(folder: folder, initialSource: source)
            } else {
                LibraryFilePicker(title: "Choose Folder for Cover", mode: .foldersOnly,
                                  identifierPrefix: "folderCover", privateLibrary: source.vaultID != nil,
                                  dismissOnSelection: false) { entries in
                    guard let target = entries.first, target.folder, !target.inTrash else { return }
                    Design.Motion.run(Design.Motion.move) { folder = target }
                }
            }
        }
    }
}

/// A folder's picture: the one it has, framed again, or another one from the same library.
struct FolderThumbnailEditor: View {
    @EnvironmentObject private var model: AppModel
    let folder: ExplorerEntry
    @State private var source: ExplorerEntry?
    @State private var picking = false
    init(folder: ExplorerEntry, initialSource: ExplorerEntry? = nil) {
        self.folder = folder
        _source = State(initialValue: initialSource)
    }
    var body: some View {
        Group {
            if let source {
                ThumbnailEditor(entry: source, another: { self.source = nil; picking = true }, onSave: save).id(source.id)
            } else if picking || folder.annotation?.folderArtwork == nil {
                LibraryFilePicker(title: "Choose Folder Picture", mode: .visual, identifierPrefix: "folder",
                    privateLibrary: folder.vaultID != nil, dismissOnSelection: false) { entries in
                        guard let chosen = entries.first else { return }
                        Design.Motion.run(Design.Motion.move) { source = framed(chosen) }
                    }
            } else {
                PanelSheet("Folder Picture", size: .page, close: .cancel) { LoadingState() }
            }
        }
        .task {
            guard source == nil, let artwork = folder.annotation?.folderArtwork else { return }
            if let found = await model.annotationArtwork(artwork.source) { source = framed(found) } else if !Task.isCancelled { picking = true }
        }
    }
    /// The picture as the folder shows it, when it is the one it has.
    private func framed(_ entry: ExplorerEntry) -> ExplorerEntry {
        guard let artwork = folder.annotation?.folderArtwork, entry.matchesFolderArtwork(artwork.source) else { return entry }
        var framed = entry; framed.thumbnail = artwork.effectiveThumbnail(original: entry.thumbnail)
        return framed
    }
    private func save(_ choice: ThumbnailChoice?) {
        guard let source, let artwork = Self.cover(for: folder, from: source, thumbnail: choice) else { return }
        model.updateAnnotation(folder, patch: .folderArtwork(artwork))
    }
    nonisolated static func cover(for folder: ExplorerEntry, from source: ExplorerEntry, thumbnail: ThumbnailChoice?) -> AlbumCover? {
        guard folder.folder, !folder.inTrash, !source.inTrash, source.kind == .image || source.kind == .video else { return nil }
        let ref: PlaylistReference
        if let id = source.vaultID {
            guard folder.vaultID != nil else { return nil }
            ref = PlaylistReference(item: id)
        } else if let path = source.publicPath, !path.isEmpty, folder.vaultID == nil, folder.publicPath?.isEmpty == false {
            ref = PlaylistReference(path: path, identity: source.publicIdentity)
        } else { return nil }
        var artwork = AlbumCover(source: ref, thumbnail: thumbnail)
        artwork.automaticThumbnail = thumbnail == nil ? true : nil
        return artwork
    }
}

/// A note kept with a file or folder; search finds it.
struct FileDescriptionEditor: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let entry: ExplorerEntry
    @State private var text: String
    @FocusState private var focused: Bool
    init(entry: ExplorerEntry) { self.entry = entry; _text = State(initialValue: entry.annotation?.note ?? "") }
    private var note: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var fits: Bool { note.utf8.count <= ItemAnnotation.maximumNoteBytes }
    private var changed: Bool { note != entry.annotation?.note ?? "" }

    var body: some View {
        PanelSheet("Description", size: .small, close: .cancel, unsaved: changed, confirm: PanelAction("Save", enabled: fits && changed, id: "description.save") {
            model.updateAnnotation(entry, patch: .note(note.isEmpty ? nil : note)); dismiss()
        }) {
            CardForm {
                Section {
                    TextEditor(text: $text).frame(minHeight: 160).focused($focused).accessibilityIdentifier("file.description")
                } header: { Text(entry.displayedName) } footer: {
                    Text(fits ? "Search finds it anywhere in the library." : "Too long. Shorten it to about 4,000 letters.").foregroundStyle(fits ? Color.secondary : Design.warning)
                }
            }
        }
        .onAppear { focused = true }
    }
}
