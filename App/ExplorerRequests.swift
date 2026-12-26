import SwiftUI
import FileManagerCore

/// A UIKit preview/menu or asynchronous picker may outlive its SwiftUI parent.
/// Bind both its contents and its eventual actions to the library that created it.
struct ExplorerPresentationScope: Equatable, Sendable {
    let presentation: UUID
    let interaction: FileInteractionSession
    let privateSession: UUID?
    @MainActor static func current(_ model: AppModel) -> Self {
        Self(presentation: model.presentationID, interaction: model.fileInteractionSession, privateSession: model.privateAlbumSession)
    }
    @MainActor func permitsInteraction(in model: AppModel) -> Bool {
        self == Self.current(model) && !model.windowClosed && !model.obscured && !model.unlockPrompt && (!model.inVault || !model.captured)
    }
}

/// Sheets over the explorer.
enum ExplorerSheet: Identifiable {
    case info([ExplorerEntry])
    case share([URL], presentation: UUID = UUID())
    case folderCoverFrom(ExplorerEntry)
    /// Move to…, Copy to… or Extract to…: a folder picker.
    case destination(DestinationRequest)
    case batchRename([ExplorerEntry])
    /// Clip Studio with these videos: join, GIF, compress.
    case clipStudio([ExplorerEntry])
    case folderColor([ExplorerEntry])
    var id: String {
        switch self {
        case .info(let items): return "info:" + items.map(\.id).joined(separator: "|")
        case .share(_, let id): return "share:" + id.uuidString
        case .folderCoverFrom(let entry): return "folder-cover-from:" + entry.id
        case .destination(let request): return "destination:" + request.id.uuidString
        case .batchRename(let items): return "rename:" + items.map(\.id).joined(separator: "|")
        case .clipStudio(let items): return "clips:" + items.map(\.id).joined(separator: "|")
        case .folderColor(let items): return "color:" + items.map(\.id).joined(separator: "|")
        }
    }
}
/// What the destination picker is for.
struct DestinationRequest: Identifiable {
    /// `choose`: pick a folder for something else (a download), reported to `chosen`.
    enum Mode: Sendable { case move, copy, extract, choose }
    let id = UUID()
    var items: [ExplorerEntry]
    var mode: Mode
    var chosen: (@MainActor (FolderTarget) -> Void)? = nil
}
enum ExplorerPrompt: Identifiable {
    case newFolder, newText, rename(ExplorerEntry), compress([ExplorerEntry]), folderWithSelection([ExplorerEntry])
    var id: String {
        switch self {
        case .newFolder: return "folder"
        case .newText: return "text"
        case .rename(let item): return "rename:" + item.id
        case .compress(let items): return "zip:" + items.map(\.id).joined(separator: "|")
        case .folderWithSelection(let items): return "group:" + items.map(\.id).joined(separator: "|")
        }
    }
    var title: String {
        switch self {
        case .newFolder: return "New Folder"
        case .newText: return "New Text File"
        case .rename(let item): return item.folder ? "Rename Folder" : "Rename"
        case .compress: return "Compress"
        case .folderWithSelection: return "New Folder with Items"
        }
    }
    var message: String {
        switch self {
        case .newFolder: return "Leave the name empty to use “New Folder”."
        case .newText: return "The file opens in the editor right away."
        case .rename(let item): return "Enter a new name for “" + item.name + "”."
        case .compress(let items): return (items.count == 1 ? "Name the archive." : "Name the archive for " + Format.count(items.count, "item") + ".") + " It is a ZIP file unless the name ends in .tar, .tar.gz or .7z."
        case .folderWithSelection(let items): return Format.count(items.count, "item") + " will move into the new folder."
        }
    }
    var placeholder: String {
        switch self {
        case .newFolder, .folderWithSelection: return "Folder name"
        case .newText: return "File name"
        case .rename: return "Name"
        case .compress: return "Archive name"
        }
    }
    var confirmTitle: String {
        switch self {
        case .newFolder, .newText, .folderWithSelection: return "Create"
        case .rename: return "Rename"
        case .compress: return "Compress"
        }
    }
    var initialText: String {
        switch self {
        case .newFolder, .folderWithSelection: return ""
        case .newText: return "Untitled.txt"
        case .rename(let item): return item.name
        case .compress(let items):
            guard items.count == 1, let item = items.first else { return "Archive.zip" }
            return FileNaming.accepted(FileNaming.split(item.name, folder: item.folder).stem, otherwise: "Archive") + ".zip"
        }
    }
}
enum ExplorerConfirmation: Identifiable {
    case trash([ExplorerEntry]), deletePermanently([ExplorerEntry]), emptyTrash, exportDecrypted([ExplorerEntry]), shareDecrypted([ExplorerEntry], stripMetadata: Bool), saveToPhotos([ExplorerEntry]), exportToFiles([ExplorerEntry])
    var id: String {
        switch self {
        case .trash(let items): return "trash:" + items.map(\.id).joined(separator: "|")
        case .deletePermanently(let items): return "purge:" + items.map(\.id).joined(separator: "|")
        case .emptyTrash: return "empty"
        case .exportDecrypted(let items): return "export:" + items.map(\.id).joined(separator: "|")
        case .shareDecrypted(let items, let strip): return "share:\(strip):" + items.map(\.id).joined(separator: "|")
        case .saveToPhotos(let items): return "photos:" + items.map(\.id).joined(separator: "|")
        case .exportToFiles(let items): return "files:" + items.map(\.id).joined(separator: "|")
        }
    }
    var title: String {
        switch self {
        case .trash(let items): return items.count == 1 ? "Move “" + items[0].name + "” to Recently Deleted?" : "Move " + Format.count(items.count, "item") + " to Recently Deleted?"
        case .deletePermanently(let items): return items.count == 1 ? "Delete “" + items[0].name + "” permanently?" : "Delete " + Format.count(items.count, "item") + " permanently?"
        case .emptyTrash: return "Empty Recently Deleted?"
        case .exportDecrypted(let items): return items.count == 1 ? "Export a decrypted copy of “" + items[0].name + "”?" : "Export decrypted copies of " + Format.count(items.count, "item") + "?"
        case .shareDecrypted: return "Share decrypted copies?"
        case .exportToFiles(let items): return items.count == 1 ? "Export a readable copy of “" + items[0].name + "”?" : "Export readable copies of " + Format.count(items.count, "item") + "?"
        case .saveToPhotos(let items): return items.count == 1 ? "Save “" + items[0].name + "” to Photos?" : "Save " + Format.count(items.count, "item") + " to Photos?"
        }
    }
    var message: String {
        switch self {
        case .trash: return "You can restore items from Recently Deleted for 30 days."
        case .deletePermanently: return "This cannot be undone."
        case .emptyTrash: return "Every item in Recently Deleted is removed for good. This cannot be undone."
        case .exportDecrypted: return "Readable copies are saved to My Files → Downloads, outside the private library. The encrypted originals stay where they are."
        case .shareDecrypted: return "Sharing needs readable copies. They are kept in protected temporary storage and removed when sharing ends or the library locks."
        case .exportToFiles: return "You choose where the copies go in Files. They are not encrypted there. The originals stay in the private library."
        case .saveToPhotos: return "The copies in Photos are not encrypted and anyone who opens Photos can see them. The originals stay in the private library."
        }
    }
}
/// Asks for one line of text, for what `ExplorerPrompt` does not know.
struct TextQuestion: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let placeholder: String
    let initial: String
    /// The verb on the confirming button.
    let action: String
    let run: @MainActor (String) -> Void
    init(_ title: String, message: String, placeholder: String, initial: String = "", action: String, run: @escaping @MainActor (String) -> Void) {
        self.title = title; self.message = message; self.placeholder = placeholder; self.initial = initial; self.action = action; self.run = run
    }
}
/// A folder in one of the two libraries.
enum FolderTarget: Hashable, Sendable {
    case publicFolder(String)
    case vaultFolder(UUID?)
}
