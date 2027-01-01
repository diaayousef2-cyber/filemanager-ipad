import SwiftUI
import FileManagerCore

// "Open With": any file as something else than its name says, for files without an extension, with a wrong one, or to read
// the source of a page. Only the way it is shown changes, never the file. A choice counts once; "Always Open This Way" keeps it
// with the file, where its description is kept (in the private library: sealed).

extension FileKind {
    /// What this kind is called as a way to show a file.
    var viewer: String {
        switch self { case .image: "Picture"; case .pdf: "PDF"; case .document: "Quick Look"; default: title }
    }
    var viewerSymbol: String { self == .document ? "eye" : symbol }
}

extension ExplorerEntry {
    /// The ways this file can be shown. Quick Look needs a readable file on the disk: private files are never written there
    /// for it, except those it is the usual viewer of, which ask first.
    var viewers: [FileKind] {
        guard !folder, !inTrash, albumID == nil else { return [] }
        return [.pdf, .video, .audio, .image, .text, .html, .archive] + (vaultID == nil || kind == .document ? [.document] : [])
    }
    /// How it always opens, chosen by the owner.
    var openAs: FileKind? { annotation?.openAs.flatMap(FileKind.init(rawValue:)).flatMap { viewers.contains($0) ? $0 : nil } }
}

/// What the first bytes of a file say, where its name says nothing.
struct FileLook: Equatable, Sendable {
    /// The extension it should have.
    let ext: String
    /// Reads as text.
    let text: Bool
    let empty: Bool
    nonisolated init(_ head: Data) {
        empty = head.isEmpty
        // The mark of a PDF may stand a little behind the beginning.
        ext = head.range(of: Data("%PDF-".utf8)) != nil ? "pdf" : FileSniffer.fileExtension(for: head)
        // Zero bytes are valid UTF-8 as well: only the wide encodings may hold any.
        text = ["txt", "html"].contains(ext) || TextDecoding.decode(head.count.isMultiple(of: 2) ? head : head.dropLast())?.encoding != nil
    }
    private static let archives: Set<String> = ["zip", "rar", "7z", "gz", "tar"]

    /// Why it cannot be shown that way, when that is plain before anything tries.
    func refusal(_ kind: FileKind, readable: Bool) -> String? {
        if empty { return kind == .text ? nil : "This file is empty." }
        switch kind {
        case .video, .audio: return text ? "This file holds text, no video or sound." : ext == "pdf" ? "This is a PDF, no video or sound." : nil
        case .image: return text ? "This file holds text, no picture the app can draw." : nil
        case .pdf: return ext == "pdf" ? nil : "This is not a PDF file."
        case .text, .html: return ext == "pdf" || (!text && ext != "bin") ? "This file holds no text (it looks like “" + ext + "”)." : nil
        // Unpacking a private one needs a readable copy: not for something that is none.
        case .archive: return text ? "This file holds text and is no archive." : !readable && !Self.archives.contains(ext) ? "This is not an archive the app knows." : nil
        case .document, .folder: return nil
        }
    }
}

extension OpenFile {
    /// What it is shown as.
    nonisolated var kind: FileKind { openedAs ?? entry.kind }
    /// Shown as something else than its name says.
    nonisolated var forced: Bool { openedAs != nil && openedAs != entry.kind }
    /// The name decoders go by.
    nonisolated var mediaName: String { forced ? "File." + (look?.ext ?? "bin") : entry.name }
    nonisolated var refusal: String? { forced ? look?.refusal(kind, readable: url != nil) : nil }
    nonisolated var isZip: Bool { forced ? look?.ext == "zip" : entry.isZip }
    /// For what goes by the entry alone: unpacking.
    nonisolated var entryAsShown: ExplorerEntry { var entry = entry; entry.kind = kind; return entry }
}

extension AppModel {
    /// Opens a file to be shown as `kind`; nil goes by its name.
    func open(_ entry: ExplorerEntry, as kind: FileKind?) async throws -> OpenFile {
        var file = try await (entry.albumBound ? openOriginal(entry) : open(entry))
        file.openedAs = kind
        if file.forced {
            let opened = file
            file.look = try? await BackgroundWork.run { FileLook(try ItemPreview.prefix(opened, count: 1_024)) }
        }
        return file
    }

    /// Shows a file as something else, or again as its name says.
    /// - Parameter player: the window it is shown in now, which gives way.
    func open(_ entry: ExplorerEntry, with kind: FileKind, insteadOf player: UUID? = nil) {
        guard !windowClosed, ofOpenLibrary(entry), entry.viewers.contains(kind) else { return }
        let siblings = kind == entry.kind ? visible : [], origin = fileInteractionSession, request = UUID(); navigationRequest = request
        attempt {
            let queue = try await ExplorerMediaQueue.make(siblings, kind: kind)
            let file = try await self.open(entry, as: kind)
            guard !self.windowClosed, origin == self.fileInteractionSession, request == self.navigationRequest else {
                if let reader = file.reader { await self.vault.release(reader) }; return
            }
            self.openedFrom = nil
            // Something may have been typed in a document while the file opened.
            if let player { if self.stage.documents[player] != nil { self.stage.retireDocument(player) } else { self.stage.close(player) } }
            // A document in the way of its own player; what was typed in it becomes a file.
            if MediaStage.supported(file), self.opened?.entry.id == entry.id { self.putDocumentAway() }
            self.present(file, queue: queue.contains { $0.id == entry.id } ? queue : [])
        }
    }

    /// Keeps how this file opens from now on; nil: by its name again.
    func keepViewer(_ kind: FileKind?, for entry: ExplorerEntry) {
        guard entry.annotation?.openAs != kind?.rawValue else { return }
        let patch = ItemAnnotationPatch.openAs(kind)
        updateAnnotation(entry, patch: patch)
        // What shows it knows at once.
        stage.noteAnnotation(patch, of: entry.id)
    }
}

extension MediaStage {
    static func supported(_ file: OpenFile) -> Bool { file.kind.media }
    func noteAnnotation(_ patch: ItemAnnotationPatch, of id: String) {
        for item in items.values where item.file.entry.id == id {
            var entry = item.file.entry
            entry.annotation = patch.applying(to: entry.annotation)
            item.follow(entry, at: nil)
        }
        for document in documents.values where document.file.entry.id == id {
            document.file.entry.annotation = patch.applying(to: document.file.entry.annotation)
        }
    }
}

/// "Open With" in the menus of viewers and players, and where a file cannot be shown.
struct OpenWithMenu: View {
    @EnvironmentObject private var model: AppModel
    let file: OpenFile
    /// The window of the player it is asked in.
    var player: UUID?
    var body: some View {
        let entry = file.entry, viewers = entry.viewers
        if !viewers.isEmpty {
            Menu("Open With", systemImage: "arrow.up.forward.app") {
                Section {
                    ForEach(viewers, id: \.self) { kind in
                        Button(kind.viewer, systemImage: kind == file.kind ? "checkmark" : kind.viewerSymbol) {
                            if kind != file.kind { model.open(entry, with: kind, insteadOf: player) }
                        }
                        .accessibilityIdentifier("openWith." + kind.rawValue)
                    }
                }
                if file.forced || entry.openAs != nil {
                    Section {
                        Toggle("Always Open This Way", systemImage: "pin", isOn: Binding(get: { entry.openAs == file.kind }, set: { model.keepViewer($0 ? file.kind : nil, for: entry) }))
                            .accessibilityIdentifier("openWith.always")
                        if entry.viewers.contains(entry.kind) {
                            Button("Use the Usual Viewer", systemImage: "arrow.uturn.backward") {
                                model.keepViewer(nil, for: entry)
                                if file.forced { model.open(entry, with: entry.kind, insteadOf: player) }
                            }
                            .accessibilityIdentifier("openWith.usual")
                        }
                    }
                }
            }
            .accessibilityIdentifier("viewer.openWith")
        }
    }
}
