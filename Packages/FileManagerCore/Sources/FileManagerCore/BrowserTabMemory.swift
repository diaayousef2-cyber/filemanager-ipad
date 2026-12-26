import Foundation

/// The pages before and after the one each tab shows, with their places, as WebKit hands them out: kept on the disk while the
/// app is away, so that a tab goes on where it was also after the app was ended. Losing it costs nothing but that.
public struct BrowserTabMemory: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let tab: UUID
        /// The page it belongs to. A tab that shows another one by now does not take it.
        public let address: String
        public let state: Data
        public init(tab: UUID, address: String, state: Data) { self.tab = tab; self.address = address; self.state = state }
    }
    /// One tab may take so much, and all together.
    public static let entryBytes = 512 * 1_024, totalBytes = 6 * 1_048_576
    public private(set) var entries: [Entry] = []

    /// `candidates`: the tab used last first. What does not fit is left out, never cut.
    public init(_ candidates: [Entry]) {
        var room = Self.totalBytes, seen = Set<UUID>()
        for entry in candidates where !entry.state.isEmpty && entry.state.count <= Self.entryBytes && entry.state.count <= room && seen.insert(entry.tab).inserted {
            entries.append(entry); room -= entry.state.count
        }
        // The same content is the same file, whichever tab was used last.
        entries.sort { $0.tab.uuidString < $1.tab.uuidString }
    }

    /// Nil for a file that is damaged: the tabs then open their addresses.
    public init?(file: Data) {
        guard let raw = try? PropertyListDecoder().decode(Self.self, from: file) else { return nil }
        self.init(raw.entries)
    }
    public func file() throws -> Data {
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        return try encoder.encode(self)
    }
    /// What the tabs that are open now may take, by tab.
    public func states(for open: [(tab: UUID, address: String)]) -> [UUID: Data] {
        let addresses = Dictionary(open.map { ($0.tab, $0.address) }, uniquingKeysWith: { first, _ in first })
        return entries.reduce(into: [:]) { if addresses[$1.tab] == $1.address { $0[$1.tab] = $1.state } }
    }
}
