import SwiftUI
import FileManagerCore

/// What the explorer remembers of places it left, in memory: the first rows of a few, for the underlay of a
/// swipe back, and how far each was scrolled. Never read media
/// bytes, decode a frame, watch directories, or write a cache to disk.
@MainActor final class FolderBackPages: ObservableObject {
    static let pageLimit = 8
    nonisolated static let entryLimit = 48
    struct Key: Equatable, Sendable {
        var origin: FileInteractionSession
        var session: UUID?
        var revision: UUID
        var context: String
        var place: DropTarget
        var title: String
        var sort: SortKey
        var ascending: Bool
        var grouped: Bool
        var kindOrder: KindOrder
        var libraryRoot: Bool
        var hiddenFiles: Bool = false
    }
    struct Page { var entries: [ExplorerEntry]; var artwork: [String: ExplorerEntry] }
    private var pages: [(Key, Page)] = []
    func page(_ key: Key) -> [ExplorerEntry]? { pages.last { $0.0 == key }?.1.entries }
    func artwork(_ key: Key) -> [String: ExplorerEntry] { pages.last { $0.0 == key }?.1.artwork ?? [:] }
    func remember(_ entries: [ExplorerEntry], artwork: [String: ExplorerEntry] = [:], at key: Key) {
        objectWillChange.send()
        // A setting change can race the listing's asynchronous reload. Never remember rows just
        // hidden under the new policy. Inspect only this bounded page, never the entire listing.
        let prefix = entries.prefix(Self.entryLimit)
        let rows: [ExplorerEntry]
        if !key.hiddenFiles, case .folder(.publicFolder) = key.place {
            rows = prefix.filter { !$0.name.hasPrefix(".") }
        } else { rows = Array(prefix) }
        pages.removeAll { $0.0 == key }
        // The saved page holds at most 48 rows. Probe those keys, never scan the full listing's artwork on navigation.
        var covers: [String: ExplorerEntry] = [:]
        if !artwork.isEmpty {
            for row in rows { if let value = artwork[row.id] { covers[row.id] = value } }
        }
        pages.append((key, Page(entries: rows, artwork: covers)))
        if pages.count > Self.pageLimit { pages.removeFirst(pages.count - Self.pageLimit) }
    }
    /// Memory pressure: the rows go, the scroll positions (a few bytes each) stay.
    func clear() {
        guard !pages.isEmpty else { return }
        objectWillChange.send(); pages.removeAll()
    }

    // MARK: Scroll positions

    /// The row at the top of the screen and how far it had scrolled, so a place that changed or is shown larger
    /// meanwhile still opens at the same row.
    struct Spot { let id: String?; let offset: CGFloat; let y: CGFloat }
    private var spots: [(context: String, spot: Spot)] = []
    func spot(_ context: String) -> Spot? { spots.last { $0.context == context }?.spot }
    func remember(_ spot: Spot?, of context: String) {
        spots.removeAll { $0.context == context }
        guard let spot else { return }
        spots.append((context, spot))
        if spots.count > 128 { spots.removeFirst(spots.count - 128) }
    }
    /// A lock or another library: nothing of the places before remains.
    func forget() { clear(); spots.removeAll() }
}

extension AppModel {
    private func previewKey(_ context: String, title: String, place: DropTarget, root: Bool) -> FolderBackPages.Key {
        .init(origin: fileInteractionSession, session: privateAlbumSession, revision: albumFilesystemRevision,
              context: context, place: place, title: title, sort: sort, ascending: ascending, grouped: groupByKind, kindOrder: kindOrder, libraryRoot: root, hiddenFiles: showHiddenFiles)
    }
    var parentPageKey: FolderBackPages.Key? {
        guard !obscured, !settingsShown, let target = swipeBackTarget, let step = place.path.dropLast().last, let place = step.target else { return nil }
        return previewKey(target.context, title: step.title, place: place, root: step.index < 0)
    }
    /// Capture the arrangement the person actually saw before navigation changes
    /// the path or clears its search. Never mislabel another (still loading) folder.
    func rememberFolderPage() {
        guard destination.explorer, !searchingEverywhere, !obscured, !loading, !filtering, itemQuery.isEmpty,
              listing.context == listingContext, let step = place.path.last, let place = step.target else { return }
        let key = previewKey(listingContext, title: step.title, place: place, root: step.index < 0)
        folderBackPages.remember(listing.items, artwork: listing.artwork, at: key)
    }

    /// A restored workspace or a deep link may never have visited its parent.
    /// Prime one bounded page for that uncommon path, using metadata only.
    func prepareParentPage(_ key: FolderBackPages.Key) async {
        guard !Task.isCancelled, parentPageKey == key, folderBackPages.page(key) == nil, case .folder(let folder) = key.place else { return }
        let cap = FolderBackPages.entryLimit
        do {
            let rows: [ExplorerEntry]
            let ranks: [String: Int]
            switch folder {
            case .vaultFolder(let parent):
                guard let session = key.session else { return }
                let members = try await vault.list(parent: parent, session: session, limit: cap - (parent == nil ? 1 : 0))
                rows = (parent == nil ? [publicMirror] : []) + members.map { Self.entry($0) }
                ranks = key.sort == .manual ? try await folderOrder.ranks(folder: parent?.uuidString ?? "", entries: rows, vault: vault, session: session) : [:]
            case .publicFolder(let path):
                let directory = path.isEmpty ? publicStore.root : try publicStore.fileURL(path)
                rows = try await BackgroundWork.run { try Self.samplePublicPage(directory, path: path, limit: cap, hidden: key.hiddenFiles) }
                ranks = key.sort == .manual ? try await folderOrder.ranks(folder: path, entries: rows, vault: nil) : [:]
            }
            let sorted = try await BackgroundWork.run {
                try ExplorerArrangement.arrange(rows, query: ItemQuery(),
                    options: .init(sort: key.sort, ascending: key.ascending, grouping: key.grouped ? .kind : .none, order: key.kindOrder),
                    manual: ranks, checkpoint: { try Task.checkCancellation() }).items
            }
            guard !Task.isCancelled, key == parentPageKey, folderBackPages.page(key) == nil else { return }
            folderBackPages.remember(sorted, at: key)
        } catch { /* Navigation itself reads and reports real errors; a preview never changes it. */ }
    }

    /// Direct children only, stopped after one viewport-sized sample. In
    /// particular don't use the normal directory listing: it reads artwork,
    /// xattrs and identities the real explorer needs but a passive preview doesn't.
    private nonisolated static func samplePublicPage(_ directory: URL, path: String, limit: Int, hidden: Bool) throws -> [ExplorerEntry] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        guard let children = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
            options: hidden ? [.skipsSubdirectoryDescendants, .skipsPackageDescendants] : [.skipsHiddenFiles, .skipsSubdirectoryDescendants, .skipsPackageDescendants]) else { throw CocoaError(.fileReadUnknown) }
        var result: [ExplorerEntry] = []
        for case let url as URL in children {
            try Task.checkCancellation()
            guard let attrs = try? url.resourceValues(forKeys: keys), attrs.isSymbolicLink != true,
                  attrs.isDirectory == true || attrs.isRegularFile == true,
                  (try? PathPolicy.existing(url.lastPathComponent)) != nil else { continue }
            let name = url.lastPathComponent, id = path.isEmpty ? name : path + "/" + name
            let isFolder = attrs.isDirectory == true
            guard (hidden || !name.hasPrefix(".")), !isFolder || !PublicStore.isManagedStage(url) else { continue }
            result.append(ExplorerEntry(id: id, name: name, kind: isFolder ? .folder : FileKind(extension: url.pathExtension),
                size: Int64(attrs.fileSize ?? 0), modified: attrs.contentModificationDate ?? .distantPast,
                anchor: isFolder && path.isEmpty && FolderSequence.anchors.contains(name), publicPath: id,
                // At most a page of them: a folder keeps its color in the picture behind a swipe.
                annotation: isFolder ? PublicStore.annotation(at: url).flatMap { $0.folderTone.map { ItemAnnotation(folderTone: $0) } } : nil))
            if result.count >= limit { break }
        }
        return result
    }
}

/// Appears only when no correctly sized picture of the place above is available. Sized by the
/// present window, populated from actual records with the same tiles and rows. It cannot
/// start a movie, prompt for access, repair a file, or receive any touches.
struct FolderBackUnderlay: View {
    let model: AppModel
    @ObservedObject var pages: FolderBackPages
    let key: FolderBackPages.Key
    let style: TileStyle
    let layout: ExplorerLayout
    /// Under the bars.
    let top: CGFloat

    var body: some View {
        ZStack(alignment: .top) {
            PageBackground(tint: Design.Topic.calm.color)
            if key.origin == model.fileInteractionSession, key.session == model.privateAlbumSession, !model.obscured, let entries = pages.page(key) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(key.title).font(Design.Typography.hero).lineLimit(1)
                        .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.m)
                    if layout == .grid { grid(entries) } else { list(entries) }
                    Spacer(minLength: 0)
                }
                .padding(.top, top)
            }
        }
        .accessibilityHidden(true).allowsHitTesting(false)
    }
    private func state(_ entry: ExplorerEntry) -> ExplorerCellState {
        var style = style
        // Pictures in memory only.
        style.presentationVisible = false; style.gallery = false; style.selecting = false
        style.pictureSide = layout == .list ? 44 : 0
        let look = TileLook(side: style.tileSize), artwork = pages.artwork(key)[entry.id]
        return ExplorerCellState(entry: entry, style: style, selected: false, highlighted: false, cut: false, artwork: artwork, look: look,
                                 pictureHeight: layout == .list ? nil : TileMetrics.pictureHeight(side: style.tileSize))
    }
    private func grid(_ entries: [ExplorerEntry]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: style.tileSize), spacing: TileLook.spacing(wanted: style.tileSize))], alignment: .leading, spacing: TileLook.spacing(wanted: style.tileSize)) {
            ForEach(entries) { ExplorerGridCell(state: state($0), model: model) }
        }
        .padding(.horizontal, TileMetrics.inset)
    }
    private func list(_ entries: [ExplorerEntry]) -> some View {
        VStack(spacing: 0) {
            ForEach(entries.prefix(30)) { entry in
                ExplorerListRow(state: state(entry), model: model).padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s)
                Divider().padding(.leading, 74)
            }
        }
        .background(Design.panel, in: .rounded(Design.Radius.panel)).padding(.horizontal, Design.Space.l + Design.Space.xs)
    }
}
