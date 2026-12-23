import SwiftUI
import FileManagerCore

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
        return state
    }
}
/// Where the private library was when it locked: its folder, its open document (with an unsaved
/// draft) and its media windows. Sealed inside the library; dropped if it cannot be read.
struct VaultWorkspace: Codable {
    var folders: [UUID]
    var destination: Destination
    var query: String
    var opened: UUID?
    var preview: PreviewWorkspace?
    var media: MediaStageSnapshot?
}

/// My Files while a private library is open: its folder, search and open document. Its media
/// windows wait on the stage, paused.
struct PublicPlace {
    var breadcrumbs: [ExplorerEntry]
    var destination: Destination
    var search: String
    var opened: OpenFile?
    var preview: PreviewWorkspace
    /// A document waiting behind the browser.
    var parked: ParkedDocument?
}

/// A separate opaque window also covers sheets, Quick Look, and full-screen players.
@MainActor final class PrivacyShield {
    static let shared = PrivacyShield()
    private var windows: [UIWindow] = []
    func show() {
        guard windows.isEmpty else { return }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            let window = UIWindow(windowScene: scene)
            window.windowLevel = .alert + 2
            window.rootViewController = UIHostingController(rootView: SwitcherCover())
            window.backgroundColor = .systemGroupedBackground
            window.isHidden = false
            windows.append(window)
        }
    }
    func hide() { windows.forEach { $0.isHidden = true; $0.rootViewController = nil }; windows.removeAll() }
}
private struct SwitcherCover: View {
    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "folder.fill").font(.system(size: 66, weight: .light)).foregroundStyle(.indigo.gradient)
                Text("File Manager").font(.largeTitle.bold())
                Text("A place for everything.").foregroundStyle(.secondary)
            }
        }.accessibilityElement(children: .combine)
    }
}
