import Foundation
import FileManagerCore

/// A folder of the public or the private library, its top level, or the private library's Public folder.
struct FolderSource: ListingSource {
    let model: AppModel

    var title: String { model.breadcrumbs.last?.name ?? model.rootName }
    var path: [PathStep] {
        [model.rootStep] + model.breadcrumbs.enumerated().map { index, folder in
            PathStep(index: index, title: folder.name, target: .folder(Self.target(of: folder)))
        }
    }
    var empty: EmptyNote { EmptyNote(title: "This folder is empty", symbol: "folder", message: "Import files or photos, create a folder, or drop items here.") }
    var abilities: ListingAbilities { [.create, .importFiles, .paste, .arrange, .group] }
    var target: DropTarget? { .folder(model.openFolderTarget) }
    static func target(of folder: ExplorerEntry) -> FolderTarget {
        folder.vaultID.map { .vaultFolder($0) } ?? .publicFolder(folder.publicPath ?? "")
    }

    var watched: URL? {
        guard !model.listsVault else { return nil }
        let path = model.publicFolder
        return path.isEmpty ? model.publicStore.root : try? model.publicStore.fileURL(path)
    }
    func load() async throws -> ListingRows {
        if model.listsVault { return ListingRows(entries: try await Self.rows(of: model.vaultFolder, vault: model.vault, store: model.publicStore, mirror: model.publicMirror)) }
        return ListingRows(entries: try await Self.rows(in: model.publicFolder, store: model.publicStore, hidden: model.showHiddenFiles))
    }
    private nonisolated static func rows(in path: String, store: PublicStore, hidden: Bool) async throws -> [ExplorerEntry] {
        try await store.list(path, hidden: hidden).map { AppModel.entry($0) }
    }
    private nonisolated static func rows(of folder: UUID?, vault: VaultStore, store: PublicStore, mirror: ExplorerEntry) async throws -> [ExplorerEntry] {
        let counts = try await vault.childCounts()
        let items = try await vault.list(parent: folder).map { item in
            var entry = AppModel.entry(item)
            if item.folder { entry.childCount = counts[item.id] ?? 0 }
            return entry
        }
        guard folder == nil else { return items }
        // The top level also holds the Public folder.
        var mirror = mirror
        mirror.childCount = try? await store.names(in: "").count
        return [mirror] + items
    }

    /// The open folder may have been moved, renamed or deleted elsewhere: its nearest folder that is still there opens.
    func lost() async -> Bool {
        let folders = model.breadcrumbs
        guard !folders.isEmpty else { return false }
        let origin = model.folderReadOrigin, vault = model.vault, store = model.publicStore
        var kept = 0
        for folder in folders {
            if let id = folder.vaultID { guard await vault.isVisible(id) else { break } }
            else if let path = folder.publicPath {
                let there = try? await BackgroundWork.run { () -> Bool in
                    var directory: ObjCBool = false
                    return FileManager.default.fileExists(atPath: try (path.isEmpty ? store.root : store.fileURL(path)).path, isDirectory: &directory) && directory.boolValue
                }
                guard there == true else { break }
            }
            kept += 1
        }
        guard kept < folders.count, model.folderReadOrigin == origin, model.breadcrumbs == folders else { return false }
        model.showToast("“" + folders[kept].name + "” is no longer here.", symbol: "folder.badge.questionmark")
        model.leaveLostFolder(keeping: kept)
        return true
    }

    func paste() {
        guard let clipboard = model.clipboard else { return }
        if clipboard.vault != model.inVault { model.paste(); return }
        if clipboard.copiesFiles == clipboard.copy { model.paste() } else { model.drop(clipboard.entries, on: .folder(model.openFolderTarget), copy: true) }
    }
    func ranks(for entries: [ExplorerEntry]) async -> [String: Int] {
        let origin = model.fileInteractionSession, target = model.openFolderTarget, vault = model.listsVault ? model.vault : nil
        do { return try await model.folderOrder.ranks(folder: FolderOrderStore.folderKey(model), entries: entries, vault: vault, session: vault == nil ? nil : model.privateAlbumSession) }
        catch {
            if origin == model.fileInteractionSession, target == model.openFolderTarget, !Task.isCancelled {
                model.notice = "The saved folder order could not be read. Its data was not overwritten."
            }
            return [:]
        }
    }
    func keep(order: [ExplorerEntry]) {
        let vault = model.listsVault ? model.vault : nil
        model.folderOrder.enqueue(folder: FolderOrderStore.folderKey(model), keys: order.map(FolderOrderStore.storedKey), vault: vault, session: vault == nil ? nil : model.privateAlbumSession)
    }
}

extension AppModel {
    var rootStep: PathStep {
        PathStep(index: -1, title: rootName, symbol: inVault ? "lock.shield" : "house", target: .folder(inVault ? .vaultFolder(nil) : .publicFolder("")))
    }
}
