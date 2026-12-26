import Foundation

/// Which windows are on screen. The app has been left only when every one of them is away: a window that goes to the
/// background beside another one is not leaving.
public struct WindowPresence: Equatable, Sendable {
    public enum Phase: Sendable { case active, inactive, background }
    private var phases: [UUID: Phase] = [:]
    public init() {}
    public subscript(window: UUID) -> Phase? { phases[window] }
    public mutating func set(_ phase: Phase, for window: UUID) { phases[window] = phase }
    public mutating func remove(_ window: UUID) { phases[window] = nil }
    public var left: Bool { !phases.isEmpty && phases.values.allSatisfy { $0 == .background } }
}

/// What a window shows of the private library.
public enum WindowRealm: Sendable, Equatable {
    case open(Bool), asking
    public static let `public` = WindowRealm.open(false), `private` = WindowRealm.open(true)
    /// Nothing of it may be seen once it has to go.
    public var secret: Bool { self != .public }
}

/// Which windows give up the library, and whether the library itself closes.
public enum LibraryLock {
    public enum Reason: Sendable, Equatable {
        /// The lock button, the panic gesture, the timeout, a recording, the locked iPad.
        case lock
        /// One window went to the background while another stays.
        case hidden(UUID)
        /// One window was closed for good.
        case closed(UUID)
    }
    public struct Decision: Equatable, Sendable {
        public var windows: Set<UUID>
        public var library: Bool
        public init(windows: Set<UUID>, library: Bool) { self.windows = windows; self.library = library }
    }
    public static func decide(_ windows: [UUID: WindowRealm], _ reason: Reason) -> Decision {
        let secret = Set(windows.filter { $0.value.secret }.keys)
        switch reason {
        case .lock: return Decision(windows: secret, library: true)
        case .hidden(let id):
            // A passcode screen nobody looks at goes; an open library is only covered.
            guard windows[id] == .asking else { return Decision(windows: [], library: false) }
            return Decision(windows: [id], library: !windows.contains { $0.key != id && $0.value == .private })
        case .closed(let id):
            guard let realm = windows[id], realm.secret else { return Decision(windows: [], library: false) }
            // Nothing shows it any more: it does not stay open unseen.
            if !windows.contains(where: { $0.key != id && $0.value == .private }) { return Decision(windows: realm == .private ? secret : [id], library: true) }
            return Decision(windows: [id], library: false)
        }
    }
}

/// Rows dragged or pasted from one window into another.
public enum WindowHandover {
    public enum Rows: Sendable { case files, albums, albumItems }
    public enum Place: Sendable { case folder, album, trash }
    public enum Answer: Sendable, Equatable {
        /// The window they arrive in does it, as with its own rows.
        case here
        /// The window that shows the library does it: private files leave only by the transfer it always uses,
        /// which is kept in its journal and never writes a silent plain copy.
        case source
        case refuse
    }
    /// - Parameter secret: the rows are items of the private library (not public files seen through it).
    public static func decide(rows: Rows, secret: Bool, from source: Bool, to target: Bool, place: Place) -> Answer {
        if source == target { return .here }
        // Albums refer to the files of one library only.
        guard rows == .files, place == .folder else { return .refuse }
        return secret && !target ? .source : .here
    }
}

/// The tabs of one browsing session that is open in several windows: each tab is in one of them, and together they are
/// what is saved.
public enum WindowTabs {
    /// The leading window's tabs first, then the others', each named after its window. None twice, none lost.
    public static func merged<Tab>(leading: [Tab], others: [(window: UUID, tabs: [Tab])], id: (Tab) -> UUID, blank: (Tab) -> Bool, named: (Tab, UUID) -> Tab) -> [Tab] {
        var seen = Set<UUID>()
        var result = leading.filter { seen.insert(id($0)).inserted }
        for other in others { for tab in other.tabs where !blank(tab) && seen.insert(id(tab)).inserted { result.append(named(tab, other.window)) } }
        return result
    }
    /// Splits off what belongs to `window`; the tab on screen stays where it is seen.
    public static func claimed<Tab>(_ tabs: [Tab], by window: UUID, shown: UUID?, id: (Tab) -> UUID, owner: (Tab) -> UUID?) -> (kept: [Tab], taken: [Tab]) {
        var kept: [Tab] = [], taken: [Tab] = []
        for tab in tabs { if owner(tab) == window, id(tab) != shown { taken.append(tab) } else { kept.append(tab) } }
        return (kept, taken)
    }
}
