import SwiftUI
import FileManagerCore

/// Once-only metadata for a swipe underlay, not another explorer. Never read
/// media bytes, decode a frame, watch directories, or write a cache to disk.
@MainActor final class FolderBackPages: ObservableObject {
    static let pageLimit = 8
    nonisolated static let entryLimit = 48
    struct Key: Equatable, Sendable {
        var origin: FileInteractionSession
        var session: UUID?
        var revision: UUID
        var context: String
        var folder: FolderTarget
        var sort: SortKey
        var ascending: Bool
        var byKind: Bool
        var kindOrder: KindOrder
        var libraryRoot: Bool
    }
    private var pages: [(Key, [ExplorerEntry])] = []
    func page(_ key: Key) -> [ExplorerEntry]? { pages.last { $0.0 == key }?.1 }
    func remember(_ entries: [ExplorerEntry], at key: Key) {
        objectWillChange.send()
        pages.removeAll { $0.0 == key }
        pages.append((key, Array(entries.prefix(Self.entryLimit))))
        if pages.count > Self.pageLimit { pages.removeFirst(pages.count - Self.pageLimit) }
    }
    func clear() {
        guard !pages.isEmpty else { return }
        objectWillChange.send(); pages.removeAll()
    }
}

extension AppModel {
    private func previewKey(_ context: String, folder: FolderTarget, root: Bool) -> FolderBackPages.Key {
        .init(origin: fileInteractionSession, session: privateAlbumSession, revision: albumFilesystemRevision,
              context: context, folder: folder, sort: sort, ascending: ascending, byKind: groupByKind,
              kindOrder: kindOrder, libraryRoot: root)
    }
    var parentPageKey: FolderBackPages.Key? {
        guard !obscured, !settingsShown, let target = swipeBackTarget else { return nil }
        let parent = destination == .trash ? nil : breadcrumbs.dropLast().last
        let folder: FolderTarget
        if inVault, parent?.publicPath == nil { folder = .vaultFolder(parent?.vaultID) }
        else { folder = .publicFolder(parent?.publicPath ?? "") }
        return previewKey(target.context, folder: folder, root: parent == nil)
    }
    /// Capture the arrangement the person actually saw before navigation changes
    /// the path or clears its search. Never mislabel another (still loading) folder.
    func rememberFolderPage() {
        guard browsingFolder, !obscured, !loading, !filtering, itemQuery.isEmpty,
              listing.context == listingContext else { return }
        let key = previewKey(listingContext, folder: openFolderTarget, root: breadcrumbs.isEmpty)
        folderBackPages.remember(listing.items, at: key)
    }

    /// A restored workspace or a deep link may never have visited its parent.
    /// Prime one bounded page for that uncommon path, using metadata only.
    func prepareParentPage(_ key: FolderBackPages.Key) async {
        guard !Task.isCancelled, parentPageKey == key, folderBackPages.page(key) == nil else { return }
        let cap = FolderBackPages.entryLimit
        do {
            let rows: [ExplorerEntry]
            let ranks: [String: Int]
            switch key.folder {
            case .vaultFolder(let parent):
                guard let session = key.session else { return }
                let members = try await vault.list(parent: parent, session: session, limit: cap - (parent == nil ? 1 : 0))
                rows = (parent == nil ? [publicMirror] : []) + members.map(Self.entry)
                ranks = key.sort == .manual ? try await folderOrder.ranks(folder: parent?.uuidString ?? "", entries: rows, vault: vault, session: session) : [:]
            case .publicFolder(let path):
                let directory = path.isEmpty ? publicStore.root : try publicStore.fileURL(path)
                rows = try await BackgroundWork.run { try Self.samplePublicPage(directory, path: path, limit: cap) }
                ranks = key.sort == .manual ? try await folderOrder.ranks(folder: path, entries: rows, vault: nil) : [:]
            }
            let sorted = try await BackgroundWork.run {
                try ExplorerArrangement.arrange(rows, query: ItemQuery(),
                    options: .init(sort: key.sort, ascending: key.ascending, grouping: key.byKind ? .kind : .none, order: key.kindOrder),
                    manual: ranks, checkpoint: { try Task.checkCancellation() }).items
            }
            guard !Task.isCancelled, key == parentPageKey, folderBackPages.page(key) == nil else { return }
            folderBackPages.remember(sorted, at: key)
        } catch { /* Navigation itself reads and reports real errors; a preview never changes it. */ }
    }

    /// Direct children only, stopped after one viewport-sized sample. In
    /// particular don't use the normal directory listing: it reads artwork,
    /// xattrs and identities the real explorer needs but a passive preview doesn't.
    private nonisolated static func samplePublicPage(_ directory: URL, path: String, limit: Int) throws -> [ExplorerEntry] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        guard let children = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants]) else { throw CocoaError(.fileReadUnknown) }
        var result: [ExplorerEntry] = []
        for case let url as URL in children {
            try Task.checkCancellation()
            guard let attrs = try? url.resourceValues(forKeys: keys), attrs.isSymbolicLink != true,
                  attrs.isDirectory == true || attrs.isRegularFile == true,
                  (try? PathPolicy.filename(url.lastPathComponent)) != nil else { continue }
            let name = url.lastPathComponent, id = path.isEmpty ? name : path + "/" + name
            result.append(ExplorerEntry(id: id, name: name, kind: attrs.isDirectory == true ? .folder : FileKind(extension: url.pathExtension),
                size: Int64(attrs.fileSize ?? 0), modified: attrs.contentModificationDate ?? .distantPast,
                anchor: attrs.isDirectory == true && path.isEmpty && FolderSequence.anchors.contains(name), publicPath: id))
            if result.count >= limit { break }
        }
        return result
    }
}

/// Appears only when no correctly sized GPU snapshot is available. Sized by the
/// present window, populated from actual parent records. A visual preview cannot
/// start a movie, prompt for access, repair a file, or receive any touches.
struct FolderBackUnderlay: View {
    @ObservedObject var model: AppModel
    @ObservedObject var pages: FolderBackPages
    let key: FolderBackPages.Key
    let style: TileStyle
    let layout: ExplorerLayout

    var body: some View {
        Group {
            if key.origin == model.fileInteractionSession, key.session == model.privateAlbumSession, !model.obscured {
                if let entries = pages.page(key) {
                    ScrollView {
                        if layout == .grid {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: max(80, style.tileSize)), spacing: Design.Space.m)],
                                      alignment: .leading, spacing: Design.Space.m) {
                                ForEach(entries) { entry in
                                    VStack(alignment: .leading, spacing: Design.Space.xs) {
                                        poster(entry, small: false).frame(height: style.imageHeight)
                                        Text(style.displayName(entry)).font(.subheadline.weight(.medium)).lineLimit(2)
                                        Text(entry.secondaryLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
                                }
                            }.padding(.horizontal, Design.Space.l)
                        } else {
                            LazyVStack(spacing: 1) {
                                ForEach(entries) { entry in
                                    HStack(spacing: 14) {
                                        poster(entry, small: true).frame(width: 44, height: 44)
                                        Text(style.displayName(entry)).font(.body).lineLimit(1)
                                        Spacer()
                                        if entry.folder { Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary) }
                                    }.padding(.horizontal).padding(.vertical, Design.Space.s).background(Design.panel)
                                }
                            }.padding(.horizontal)
                        }
                        if key.libraryRoot { LibraryRootFooter().environmentObject(model) }
                        else if entries.isEmpty { ContentUnavailableView("This folder is empty", systemImage: "folder") }
                    }.scrollDisabled(true)
                } else { ProgressView() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Design.canvas).accessibilityHidden(true).allowsHitTesting(false)
    }

    private func poster(_ entry: ExplorerEntry, small: Bool) -> some View {
        Rectangle().fill(Design.color(entry.kind).opacity(0.08).gradient)
            .overlay {
                if let image = ThumbnailLoader.shared.placeholder(entry, session: style.session) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: entry.kind.symbol).font(.system(size: small ? 20 : 38, weight: .light))
                        .symbolRenderingMode(.hierarchical).foregroundStyle(Design.color(entry.kind))
                }
            }.clipShape(RoundedRectangle(cornerRadius: small ? Design.Radius.control : Design.Radius.tile, style: .continuous))
    }
}
