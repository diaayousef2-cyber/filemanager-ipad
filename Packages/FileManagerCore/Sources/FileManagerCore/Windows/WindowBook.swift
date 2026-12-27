import Foundation

/// The public place a window shows, to come back to after a restart. There is no field for anything private: a window
/// that shows the private library hands in the public place that waits behind it.
public struct WindowPlace: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case files, trash, albums }
    public var kind: Kind
    /// The open public folder; empty for the top level.
    public var folder: String
    public var album: UUID?
    /// The open public document.
    public var document: String?
    /// The browser covers the place.
    public var browsing: Bool

    public init(kind: Kind = .files, folder: String = "", album: UUID? = nil, document: String? = nil, browsing: Bool = false) {
        self.kind = kind; self.folder = kind == .files ? folder : ""; self.album = kind == .albums ? album : nil
        self.document = document; self.browsing = browsing
    }
    /// Only what can be a public path is ever opened.
    public var checked: WindowPlace {
        var place = self
        if !place.folder.isEmpty, (try? PathPolicy.existing(place.folder)) == nil { place.folder = "" }
        if let document = place.document, (try? PathPolicy.existing(document)) == nil { place.document = nil }
        return place
    }
}

/// One window as it is remembered: by the name iPadOS gives its session, and the name its browser tabs carry.
public struct WindowRecord: Codable, Equatable, Sendable {
    public let session: String
    public let window: UUID
    public var place: WindowPlace
    /// It shows the browser every tab belongs to that no other window has.
    public var leads: Bool
    public init(session: String, window: UUID, place: WindowPlace, leads: Bool) {
        self.session = session; self.window = window; self.place = place; self.leads = leads
    }
}

/// The windows to bring back. Kept only while there are several: a single window starts at the top, as it always did.
public struct WindowBook: Codable, Equatable, Sendable {
    public static let limit = 24
    public private(set) var records: [WindowRecord] = []
    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // One record that cannot be read does not cost the others.
        records = try values.decode([Readable].self, forKey: .records).compactMap(\.record)
        tidy()
    }
    private struct Readable: Decodable {
        let record: WindowRecord?
        init(from decoder: Decoder) throws { record = try? WindowRecord(from: decoder) }
    }

    public subscript(session: String) -> WindowRecord? { records.first { $0.session == session } }

    /// True when something changed.
    @discardableResult public mutating func note(_ record: WindowRecord) -> Bool {
        var record = record; record.place = record.place.checked
        guard self[record.session] != record else { return false }
        records.removeAll { $0.session == record.session || $0.window == record.window }
        records.append(record)
        tidy()
        return true
    }
    @discardableResult public mutating func forget(_ session: String) -> Bool {
        let before = records.count
        records.removeAll { $0.session == session }
        return records.count != before
    }
    /// Windows iPadOS no longer knows are gone.
    @discardableResult public mutating func keep(_ sessions: Set<String>) -> Bool {
        let before = records.count
        records.removeAll { !sessions.contains($0.session) }
        return records.count != before
    }
    private mutating func tidy() {
        var sessions = Set<String>(), windows = Set<UUID>(), led = false
        var kept: [WindowRecord] = []
        for record in records.reversed() {
            guard !sessions.contains(record.session), !windows.contains(record.window) else { continue }
            sessions.insert(record.session); windows.insert(record.window)
            kept.append(record)
            if kept.count == Self.limit { break }
        }
        records = kept.reversed()
        for index in records.indices.reversed() where records[index].leads { if led { records[index].leads = false }; led = true }
    }

    /// Several windows are remembered, one alone is not.
    public static func remembers(windows: Int) -> Bool { windows > 1 }

    public static func read(_ url: URL) -> WindowBook {
        guard let data = try? BoundedIO.read(url, limit: 1_048_576), var book = try? JSONDecoder().decode(WindowBook.self, from: data) else { return WindowBook() }
        for index in book.records.indices { book.records[index].place = book.records[index].place.checked }
        return book
    }
    public func write(_ url: URL) throws {
        if records.isEmpty {
            // A directory in this slot is damaged state, not a tree that cleanup owns.
            guard try FileSystemSupport.Stamp.existing(url) != nil else { return }
            // A directory could also arrive *after* the check above. Only unlink a file;
            // a recursive Foundation removal must never own the tree that replaced it.
            do { try FileSystemSupport.unlinkFile(url) }
            catch let error where FileSystemSupport.isMissing(error) { return }
            return
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}
