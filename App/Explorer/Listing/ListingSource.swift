import SwiftUI
import FileManagerCore

/// One place the explorer can show: a folder of either library, Recently Deleted, everything a search finds, or
/// an album. The screen, its bars, menus, drags and keys ask the source and never the place itself, so a new kind
/// of place gets all of them by answering these questions.
///
/// A source is a small value made on demand from the model (`AppModel.source`); it holds no state of its own.
@MainActor protocol ListingSource {
    var model: AppModel { get }

    // What it is
    var title: String { get }
    /// From the top of the library to this place, for the path under the title, Back by swiping and drops.
    var path: [PathStep] { get }
    /// One line under the title, when the place needs explaining.
    var note: String? { get }
    var empty: EmptyNote { get }
    var abilities: ListingAbilities { get }
    /// Titles of the sections, where the kind's own does not fit.
    func sectionTitle(_ kind: FileKind) -> String?

    // What it holds
    /// Reads everything the place holds. Heavy work leaves the main actor.
    func load() async throws -> ListingRows
    /// The folder on disk to watch for changes from outside the app.
    var watched: URL? { get }
    /// Told when `load` failed or found nothing. True when it went to another place instead.
    func lost() async -> Bool

    // How it looks
    /// Setting it stores the choice where this place keeps it.
    var display: ListingDisplay { get nonmutating set }
    var sortKeys: [SortKey] { get }
    func sortTitle(_ key: SortKey) -> String
    /// The places given by hand, by row identifier (for `SortKey.manual`).
    func ranks(for entries: [ExplorerEntry]) async -> [String: Int]
    /// Keeps `order` (every row of the place) as arranged by hand.
    func keep(order: [ExplorerEntry])

    // What can be done here
    /// Opens a tapped row.
    func open(_ entry: ExplorerEntry)
    /// Where new things go: drops on empty space, pasted items.
    var target: DropTarget? { get }
    func paste()
    /// What the delete key, the red swipe and the bar's trash do here.
    var removal: Removal { get }
    func remove(_ entries: [ExplorerEntry])
    func rename(_ entry: ExplorerEntry)
    /// What can be added here besides files and folders, for the Add menu, a press on empty space and the palette.
    func placeActions() -> [ItemActionGroup]
    /// Actions on the open place itself, for its ⋯ menu and the palette.
    func ownActions() -> [ItemActionGroup]
    /// May change, add or drop the usual actions on rows (`ItemActions.standard`).
    func actions(for entries: [ExplorerEntry], standard: [ItemActionGroup]) -> [ItemActionGroup]
}

struct ListingRows: Sendable {
    var entries: [ExplorerEntry]
    /// Pictures of rows that show another file's, by row identifier.
    var artwork: [String: ExplorerEntry] = [:]
}

/// What an open place takes part in. What a single row allows follows from the row.
struct ListingAbilities: OptionSet, Sendable {
    let rawValue: Int
    /// New folders and text files are made here.
    static let create = Self(rawValue: 1)
    /// Files from other apps, Photos and the camera arrive here (or in the usual place for them).
    static let importFiles = Self(rawValue: 2)
    static let paste = Self(rawValue: 4)
    /// Rows can be arranged by hand.
    static let arrange = Self(rawValue: 8)
    /// Rows come from many folders and say which.
    static let mixed = Self(rawValue: 16)
    static let group = Self(rawValue: 32)
}

/// How a place shows its rows. Folders share one set of choices; an album keeps its own.
struct ListingDisplay: Equatable {
    var layout = ExplorerLayout.grid
    var tileSize = TileSize.usual
    var hideNames = false
    var showExtensions = true
    var largeVideos = true
    var liveThumbnails = true
    var sort = SortKey.name
    var ascending = true
    var grouped = true
    /// Nil: the app's accent.
    var tint: Color?
    /// Whether arranging has to run again after a change to `other`.
    func arranges(like other: ListingDisplay) -> Bool { sort == other.sort && ascending == other.ascending && grouped == other.grouped }
}

/// One level of the path. `index` is its breadcrumb, -1 the top of the library.
struct PathStep: Identifiable, Equatable {
    let index: Int
    let title: String
    var symbol: String?
    /// Where rows dropped on it go; nil takes none.
    var target: DropTarget?
    var id: Int { index }
}

/// Where rows can be dropped, pasted or sent.
enum DropTarget: Hashable, Sendable {
    case folder(FolderTarget)
    /// An album; nil is the top of the albums, which holds albums only.
    case album(UUID?)
    case trash
}

struct EmptyNote: Equatable {
    var title: String
    var symbol: String
    var message: String
}

/// How rows leave a place.
struct Removal: Equatable {
    var title: String
    var symbol: String
    /// The original goes, rather than its place in a list.
    var destructive = true
}

// MARK: What most places share

extension ListingSource {
    var note: String? { nil }
    var watched: URL? { nil }
    var target: DropTarget? { path.last?.target }
    var sortKeys: [SortKey] { SortKey.allCases.filter { $0 != .manual || abilities.contains(.arrange) } }
    func sortTitle(_ key: SortKey) -> String { key.rawValue }
    var removal: Removal { Removal(title: "Delete", symbol: "trash") }
    func sectionTitle(_ kind: FileKind) -> String? { nil }
    func lost() async -> Bool { false }
    func ranks(for entries: [ExplorerEntry]) async -> [String: Int] { [:] }
    func keep(order: [ExplorerEntry]) {}
    func open(_ entry: ExplorerEntry) { model.openItem(entry) }
    func paste() { model.paste() }
    func remove(_ entries: [ExplorerEntry]) { model.delete(entries) }
    func rename(_ entry: ExplorerEntry) { model.prompt = .rename(entry) }
    func placeActions() -> [ItemActionGroup] { [] }
    func ownActions() -> [ItemActionGroup] { [] }
    func actions(for entries: [ExplorerEntry], standard: [ItemActionGroup]) -> [ItemActionGroup] { standard }
    /// The choices folders and Recently Deleted share, kept in the app's settings.
    var display: ListingDisplay {
        get { model.folderDisplay }
        nonmutating set { model.folderDisplay = newValue }
    }
}

extension AppModel {
    /// The place on screen, or everything a search in all folders finds.
    var source: any ListingSource { searchingEverywhere ? SearchSource(model: self) : place }
    /// Under the browser lies the place it covered: until it has gone from the screen nothing of it may change.
    var shownDestination: Destination {
        guard destination == .browser else { return destination }
        return breadcrumbs.first?.albumID != nil ? .albums : behindBrowser ?? .files
    }
    /// The open place itself, also while a search covers it.
    var place: any ListingSource {
        switch shownDestination {
        case .trash: TrashSource(model: self)
        case .albums: AlbumSource(model: self)
        case .files, .browser: FolderSource(model: self)
        }
    }
    var display: ListingDisplay {
        get { source.display }
        set { source.display = newValue }
    }
    /// A slider for the size begins or ends. Meanwhile the list only draws its tiles larger or smaller, and nothing is stored.
    func changeSize(_ began: Bool) {
        if began { sizing = display.tileSize; sizingContext = listingContext; return }
        guard let size = sizing else { return }
        sizing = nil
        // The library locked or another place opened under the finger: it was not asked for there.
        guard sizingContext == listingContext else { return }
        if display.tileSize != TileSize.settled(size) { display.tileSize = TileSize.settled(size) }
    }
    /// The look of every folder, as one value.
    var folderDisplay: ListingDisplay {
        get {
            ListingDisplay(layout: layout, tileSize: tileSize, hideNames: hideNames, showExtensions: showExtensions, largeVideos: largeVideoTiles,
                           sort: sort, ascending: ascending, grouped: groupByKind)
        }
        set {
            // Each stores itself and arranges again when it has to, only when it changed.
            if layout != newValue.layout { layout = newValue.layout }
            if tileSize != newValue.tileSize { tileSize = newValue.tileSize }
            if hideNames != newValue.hideNames { hideNames = newValue.hideNames }
            if showExtensions != newValue.showExtensions { showExtensions = newValue.showExtensions }
            if largeVideoTiles != newValue.largeVideos { largeVideoTiles = newValue.largeVideos }
            if sort != newValue.sort { sort = newValue.sort }
            if ascending != newValue.ascending { ascending = newValue.ascending }
            if groupByKind != newValue.grouped { groupByKind = newValue.grouped }
        }
    }
}
