import Foundation
import FileManagerCore

/// What a document or player keeps while it is off the screen.
struct PreviewWorkspace: Codable {
    var note: String?
    /// The exact bytes and original identity that the in-memory draft began
    /// from. Preserve them across lock/background, never silently rebase.
    var noteBaseline: Data?
    var noteIdentity: PublicFileIdentity?
    var seconds = 0.0
    var rate: Float = 1
    var edits = VideoEdits()
    var repeatMode = PlaybackRepeat.off
    var shuffle = false
    /// Off, the item stops at its end (or plays again, when repeating) instead of going on.
    var playNext = true
    var usingVLC = false
    var wasPlaying = true
    /// The A–B loop (picture groups and sealed private windows keep it).
    var loop: ABLoop?

    static let defaultRepeatKey = "defaultRepeat", defaultPlayNextKey = "defaultPlayNext", defaultShuffleKey = "defaultShuffle"
    /// A newly opened item's playback: the defaults chosen in Settings → Media.
    static var fresh: PreviewWorkspace {
        var state = PreviewWorkspace()
        let defaults = UserDefaults.standard
        state.repeatMode = PlaybackRepeat(rawValue: defaults.string(forKey: defaultRepeatKey) ?? "") ?? .off
        state.playNext = defaults.object(forKey: defaultPlayNextKey) as? Bool ?? true
        state.shuffle = state.playNext && defaults.bool(forKey: defaultShuffleKey)
        state.rate = Float(PlaybackSpeed.usual)
        return state
    }
}
/// Where the private library was when it locked: its folder, its open document (with an unsaved
/// draft) and its media windows. Sealed inside the library; dropped if it cannot be read.
struct VaultWorkspace: Codable {
    var folders: [UUID]
    /// The open album, when one was open instead of a folder.
    var album: UUID? = nil
    var destination: Destination
    var query: String
    var opened: UUID?
    /// The `FileKind` it was shown as, when its name says something else.
    var openedAs: String? = nil
    var preview: PreviewWorkspace?
    var media: MediaStageSnapshot?
    /// Unsaved texts of the library's other windows; each becomes a file of its own when the library opens again.
    var drafts: [Draft]? = nil
    /// Nothing but `drafts`.
    var textsOnly: Bool? = nil
    struct Draft: Codable { let item: UUID, name: String, text: String }
}

/// My Files while a private library is open: its folder, search and open document. Its media
/// windows wait on the stage, paused.
struct PublicPlace {
    var breadcrumbs: [ExplorerEntry]
    var destination: Destination
    var search: String
    var searchEverywhere: Bool
    var searchTokens: [SearchToken]
    var behindBrowser: Destination?
    var opened: OpenFile?
    var preview: PreviewWorkspace
    /// A document waiting behind the browser.
    var parked: ParkedDocument?
}
