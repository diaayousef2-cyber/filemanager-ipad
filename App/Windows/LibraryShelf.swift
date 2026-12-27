import Foundation
import Observation
import FileManagerCore

/// The albums and picture groups of one library, once for every window that shows it: an edit in one window is there
/// in the others at once, and all of them save one list. Reading and saving are in `AppModel+Albums` and
/// `PictureGroupsModel`. The private library's shelf is thrown away with every lock.
@MainActor @Observable final class LibraryShelf {
    @ObservationIgnored let privately: Bool
    /// The library closed: a late answer of the store changes nothing any more.
    @ObservationIgnored var closed = false
    init(privately: Bool) { self.privately = privately }

    var albums: [FileAlbum] = []
    var loadFailed = false
    var loading = true
    @ObservationIgnored var generation = UUID()
    /// The newest read of this particular shelf, shared with file jobs that need its verified albums.
    @ObservationIgnored var albumRead: (generation: UUID, task: Task<Void, Never>)?
    /// When the albums were read last, so that a list that cannot be read is not tried over and over.
    @ObservationIgnored var read = 0.0
    /// At most one in-flight write and one latest pending snapshot. The lock
    /// barrier waits for the drain, including its final queued snapshot.
    @ObservationIgnored var save: Task<Void, Never>?
    @ObservationIgnored var pending: AlbumWrite?
    /// Source changes invalidate resolution; appearance-only changes do not.
    var sourceRevisions: [UUID: UUID] = [:]
    var rowRevisions: [UUID: UUID] = [:]

    /// Saved picture groups, read the first time they are needed.
    var groups: [PictureGroup] = []
    var groupsState = PictureGroupsState.unread
    @ObservationIgnored var groupGeneration = UUID()
    @ObservationIgnored var groupRead: (generation: UUID, task: Task<Void, Never>)?
    /// Saves run one after another, so an older list never overwrites a newer one.
    @ObservationIgnored var groupSave: Task<Void, Never>?
    /// Superseded group edits are replaced in memory before the next write.
    @ObservationIgnored var pendingGroups: PictureGroupWrite?
}
