import SwiftUI
import FileManagerCore

/// What a window passes on to `AppCenter`: it is there once for all windows, under the names the screens use.
extension AppModel {
    // Settings
    var muteAllMedia: Bool { get { center.muteAllMedia } set { center.muteAllMedia = newValue } }
    var hardwareMonitor: Bool { get { center.hardwareMonitor } set { center.hardwareMonitor = newValue } }
    var showTouches: Bool { get { center.showTouches } set { center.showTouches = newValue } }
    var privacyTimeout: PrivacyTimeout { get { center.privacyTimeout } set { center.privacyTimeout = newValue } }
    var lockFaceDown: Bool { get { center.lockFaceDown } set { center.lockFaceDown = newValue } }
    var hideFromScreenshots: Bool { get { center.hideFromScreenshots } set { center.hideFromScreenshots = newValue } }
    var ascending: Bool { get { center.ascending } set { center.ascending = newValue } }
    var sort: SortKey { get { center.sort } set { center.sort = newValue } }
    var layout: ExplorerLayout { get { center.layout } set { center.layout = newValue } }
    var tileSize: Double { get { center.tileSize } set { center.tileSize = newValue } }
    var hideNames: Bool { get { center.hideNames } set { center.hideNames = newValue } }
    var largeVideoTiles: Bool { get { center.largeVideoTiles } set { center.largeVideoTiles = newValue } }
    var groupByKind: Bool { get { center.groupByKind } set { center.groupByKind = newValue } }
    var kindOrder: KindOrder { get { center.kindOrder } set { center.kindOrder = newValue } }
    var showExtensions: Bool { get { center.showExtensions } set { center.showExtensions = newValue } }
    var showHiddenFiles: Bool { get { center.showHiddenFiles } set { center.showHiddenFiles = newValue } }
    var confirmDeletion: Bool { get { center.confirmDeletion } set { center.confirmDeletion = newValue } }

    // Handed from window to window
    var clipboard: FileClipboard? { get { center.clipboard } set { center.clipboard = newValue } }
    var recentDestinations: [RecentDestination] { get { center.recentDestinations } set { center.recentDestinations = newValue } }
    var activeExplorerDrag: UUID? { get { center.activeExplorerDrag } set { center.activeExplorerDrag = newValue } }
    var draggedEntries: [ExplorerEntry] { get { center.draggedEntries } set { center.draggedEntries = newValue } }
    var dragIndex: ExplorerDragIndex { center.dragIndex }
    var dragging: Set<String> { center.dragIndex.ids }

    // The private library
    var hasVault: Bool { get { center.hasVault } set { center.hasVault = newValue } }
    var pendingLock: Task<Void, Never>? { center.pendingLock }
    var sealedWorkspaces: [Data] { get { center.sealedWorkspaces } set { center.sealedWorkspaces = newValue } }
    var inactiveSince: TimeInterval? { get { center.inactiveSince } set { center.inactiveSince = newValue } }
    var captured: Bool { center.captured }

    // Albums and picture groups of the library this window shows
    var shelf: LibraryShelf { inVault ? center.privateShelf : center.publicShelf }
    var playlists: [FileAlbum] { get { shelf.albums } set { shelf.albums = newValue } }
    var playlistLoadFailed: Bool { get { shelf.loadFailed } set { shelf.loadFailed = newValue } }
    var loadingPlaylists: Bool { get { shelf.loading } set { shelf.loading = newValue } }
    var albumsRead: Double { shelf.read }
    var playlistGeneration: UUID { get { shelf.generation } set { shelf.generation = newValue } }
    var playlistSave: Task<Void, Never>? { get { shelf.save } set { shelf.save = newValue } }
    var pendingAlbumWrite: AlbumWrite? { get { shelf.pending } set { shelf.pending = newValue } }
    var albumSourceRevisions: [UUID: UUID] { get { shelf.sourceRevisions } set { shelf.sourceRevisions = newValue } }
    var albumRowRevisions: [UUID: UUID] { get { shelf.rowRevisions } set { shelf.rowRevisions = newValue } }
    var pictureGroups: [PictureGroup] { get { shelf.groups } set { shelf.groups = newValue } }
    var pictureGroupsState: PictureGroupsState { get { shelf.groupsState } set { shelf.groupsState = newValue } }
    var pictureGroupGeneration: UUID { get { shelf.groupGeneration } set { shelf.groupGeneration = newValue } }
    var pictureGroupSave: Task<Void, Never>? { get { shelf.groupSave } set { shelf.groupSave = newValue } }
    var pendingPictureGroupWrite: PictureGroupWrite? { get { shelf.pendingGroups } set { shelf.pendingGroups = newValue } }
}
