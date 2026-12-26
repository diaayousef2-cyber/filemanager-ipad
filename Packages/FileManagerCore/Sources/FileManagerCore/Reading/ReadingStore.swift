import Foundation

/// Where a reading list lies: beside the public browser's files, or sealed inside the private library.
public protocol ReadingStore: Sendable {
    /// The list as it was saved; nil when there is none yet. `damaged`: it is there and can never be read again.
    func list() async throws -> (data: Data?, damaged: Bool)
    func saveList(_ data: Data) async throws
    /// Keeps a list nobody can read beside the next one.
    func setListAside() async throws
    /// All files of a page at once, or none. Takes the place of an earlier copy.
    func publish(_ packet: ReadingPacket) async throws
    func file(_ id: UUID, _ name: String) async throws -> Data
    func remove(_ ids: Set<UUID>) async throws
    /// The pages that lie there, whatever the list says.
    func pages() async throws -> Set<UUID>
}

extension ReadingStore {
    /// What a page says about itself, for a list that has to be made again. A damaged one is left out.
    public func entries(of ids: Set<UUID>) async throws -> [ReadingEntry] {
        var found: [ReadingEntry] = []
        for id in ids {
            try Task.checkCancellation()
            guard let data = try? await file(id, ReadingPacket.entryFile), let entry = try? JSONDecoder().decode(ReadingEntry.self, from: data), entry.id == id else { continue }
            found.append(entry)
        }
        return found
    }
}

/// One folder for each page, named by its identity. `seal` and `open` stand between the bytes and the disk.
struct ReadingFolders: Sendable {
    let root: URL
    var seal: @Sendable (Data, UUID, String) throws -> Data = { data, _, _ in data }
    var open: @Sendable (Data, UUID, String) throws -> Data = { data, _, _ in data }

    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true) }

    /// The files are complete and on the drive before their folder gets its name, so a page is there whole or not at all.
    func publish(_ packet: ReadingPacket) throws {
        let files = FileManager.default, id = packet.entry.id
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        try FileSystemSupport.requireSpace(UInt64(max(0, packet.entry.bytes)), near: root)
        let staged = root.appendingPathComponent("." + UUID().uuidString.lowercased() + ".new", isDirectory: true)
        try files.createDirectory(at: staged, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
        defer { try? files.removeItem(at: staged) }
        for (name, data) in packet.files {
            try Task.checkCancellation()
            guard ReadingPacket.allowed(name) else { throw FMError.invalidPath }
            let url = staged.appendingPathComponent(name)
            try seal(data, id, name).write(to: url, options: [.withoutOverwriting, .completeFileProtection])
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try FileSystemSupport.synchronizeData(handle, at: url)
        }
        try FileSystemSupport.synchronizeDirectory(staged)
        let target = folder(id)
        do { try FileSystemSupport.renameExclusively(staged, to: target) }
        catch FMError.nameTaken { try FileSystemSupport.exchange(staged, target) }
        try FileSystemSupport.synchronizeDirectory(root)
    }

    func file(_ id: UUID, _ name: String) throws -> Data {
        guard ReadingPacket.allowed(name) else { throw FMError.invalidPath }
        return try open(BoundedIO.read(folder(id).appendingPathComponent(name), limit: ReadingPacket.fileLimit + 28), id, name)
    }

    func remove(_ ids: Set<UUID>) throws {
        var failure: Error?
        for id in ids {
            do { try FileSystemSupport.remove(folder(id)) }
            catch let error where FileSystemSupport.isMissing(error) {} catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    func pages() throws -> Set<UUID> {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: root.path) }
        catch let error where FileSystemSupport.isMissing(error) { return [] }
        return Set(names.compactMap { name in UUID(uuidString: name).flatMap { $0.uuidString.lowercased() == name ? $0 : nil } })
    }

    /// What an interrupted save left behind. Only while nothing is being saved.
    func clean() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix(".") && name.hasSuffix(".new") {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name, isDirectory: true))
        }
    }
}

/// The public browser's reading list, in a folder of its own.
public actor PublicReadingStore: ReadingStore {
    private let folders: ReadingFolders
    private let listURL: URL
    private var opened = false
    public static let listLimit = 16 * 1_048_576

    public init(root: URL) { folders = ReadingFolders(root: root); listURL = root.appendingPathComponent("List.json") }

    public func list() throws -> (data: Data?, damaged: Bool) {
        if !opened { opened = true; folders.clean() }
        do { return (try BoundedIO.read(listURL, limit: Self.listLimit), false) }
        catch let error where FileSystemSupport.isMissing(error) { return (nil, false) }
    }
    public func saveList(_ data: Data) throws {
        guard data.count <= Self.listLimit else { throw FMError.tooLarge }
        try FileManager.default.createDirectory(at: folders.root, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        try FileSystemSupport.publish(data, to: listURL, replacing: true, durability: .ordered)
    }
    public func setListAside() throws {
        try FileSystemSupport.move(listURL, to: listURL.deletingLastPathComponent().appendingPathComponent("List-damaged-" + UUID().uuidString.prefix(8) + ".json"))
    }
    public func publish(_ packet: ReadingPacket) throws { try folders.publish(packet) }
    public func file(_ id: UUID, _ name: String) throws -> Data { try folders.file(id, name) }
    public func remove(_ ids: Set<UUID>) throws { try folders.remove(ids) }
    public func pages() throws -> Set<UUID> { try folders.pages() }
}
